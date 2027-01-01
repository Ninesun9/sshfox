package main

import (
	"context"
	"errors"
	"sshfoxwin/internal/domain"
	"sshfoxwin/internal/transport"
	"time"
)

// 节点独立持有控制连接。交互终端另行拨号，关标签不会释放节点。
type node struct {
	host     domain.Host
	auth     transport.Auth
	ctx      context.Context
	cancel   context.CancelFunc
	client   *transport.Client
	wake     chan struct{}
	snapshot NodeState
}
type NodeState struct {
	Online bool                 `json:"online"`
	Error  string               `json:"error"`
	At     int64                `json:"at"`
	Data   *transport.Resources `json:"data"`
}

func (a *App) NodeStates() map[string]NodeState {
	a.mu.Lock()
	defer a.mu.Unlock()
	return a.snapshotLocked()
}

type NodeSnapshot struct {
	Version uint64               `json:"version"`
	Nodes   map[string]NodeState `json:"nodes,omitempty"`
}

// 空快照也要发布版本变化，以便断开最后一个节点时清除界面。
func (a *App) NodeChanges(version uint64) NodeSnapshot {
	a.mu.Lock()
	defer a.mu.Unlock()
	result := NodeSnapshot{Version: a.nodeVersion}
	if version != a.nodeVersion {
		result.Nodes = a.snapshotLocked()
	}
	return result
}
func (a *App) snapshotLocked() map[string]NodeState {
	result := map[string]NodeState{}
	for id, n := range a.nodes {
		result[id] = n.snapshot
	}
	return result
}
func (a *App) ConnectNode(id string, auth transport.Auth) (ConnectResult, error) {
	h, err := a.store.Host(id)
	if err != nil {
		return ConnectResult{}, err
	}
	return a.connectVerified(h, auth, 100, 30, false, true)
}
func (a *App) attachNode(h domain.Host, auth transport.Auth, c *transport.Client) ConnectResult {
	ctx, cancel := context.WithCancel(a.ctx)
	n := &node{host: h, auth: auth, client: c, ctx: ctx, cancel: cancel, wake: make(chan struct{}, 1), snapshot: NodeState{Online: true}}
	a.mu.Lock()
	if old := a.nodes[h.ID]; old != nil {
		old.cancel()
	}
	a.nodes[h.ID] = n
	a.nodeVersion++
	a.mu.Unlock()
	go a.watchNode(n)
	return ConnectResult{Status: "connected"}
}
func (a *App) DisconnectNode(id string) {
	a.mu.Lock()
	defer a.mu.Unlock()
	if n := a.nodes[id]; n != nil {
		delete(a.nodes, id)
		a.nodeVersion++
		n.cancel()
	}
}
func (a *App) onlineNode(id string) (*node, error) {
	a.mu.Lock()
	defer a.mu.Unlock()
	n := a.nodes[id]
	if n == nil || !n.snapshot.Online || n.ctx.Err() != nil {
		return nil, errors.New("请先接入节点")
	}
	return n, nil
}
func (a *App) OpenNodeTerminal(id string) (ConnectResult, error) {
	n, e := a.onlineNode(id)
	if e != nil {
		return ConnectResult{}, e
	}
	return a.connectVerified(n.host, n.auth, 100, 30, true, false)
}
func (a *App) RefreshNode(id string) {
	a.mu.Lock()
	defer a.mu.Unlock()
	if n := a.nodes[id]; n != nil {
		select {
		case n.wake <- struct{}{}:
		default:
		}
	}
}
func (a *App) watchNode(n *node) {
	c := n.client
	defer func() {
		if c != nil {
			c.Close()
		}
	}()
	backoff := 5 * time.Second
	for n.ctx.Err() == nil {
		delay := 5 * time.Second
		var err error
		if c == nil {
			c, err = a.dialNode(n.ctx, n.host, n.auth, func(k transport.HostKey) error { return verifyKnown(n.host, k) })
		}
		state := NodeState{}
		if err == nil {
			data, e := c.Sample(n.ctx)
			err = e
			if e == nil {
				state.Data = &data
			}
			if !c.Alive() || errors.Is(e, transport.ErrSampleTimeout) {
				if !c.Alive() {
					err = transport.ErrSampleTimeout
				}
				c.Close()
				c = nil
			}
		}
		if n.ctx.Err() != nil {
			return
		}
		state.At = time.Now().UnixMilli()
		state.Online = c != nil
		if err != nil {
			state.Error = err.Error()
		}
		if c == nil {
			delay = backoff
			backoff = min(2*backoff, time.Minute)
		} else {
			backoff = 5 * time.Second
		}
		a.mu.Lock()
		n.client = c
		state.At = max(state.At, n.snapshot.At+1)
		n.snapshot = state
		if a.nodes[n.host.ID] == n {
			a.nodeVersion++
		}
		a.mu.Unlock()
		if err != nil && c == nil && !transport.RetryNetwork(err) {
			return
		}
		select {
		case <-n.ctx.Done():
			return
		case <-time.After(delay):
		case <-n.wake:
		}
	}
}

func (a *App) jobNode(project, id string, execute bool) (context.Context, *transport.Client, error) {
	if e := a.store.Authorize(project, id, execute); e != nil {
		return nil, nil, e
	}
	a.mu.Lock()
	defer a.mu.Unlock()
	n := a.nodes[id]
	if n == nil || n.client == nil || n.ctx.Err() != nil {
		return nil, nil, errors.New("节点未接入")
	}
	return n.ctx, n.client, nil
}
func (a *App) SubmitJob(project, id, dir, command string) (string, error) {
	ctx, c, e := a.jobNode(project, id, true)
	if e != nil {
		return "", e
	}
	if e = transport.ValidateJob(dir, command); e != nil {
		return "", e
	}
	base, e := a.receiptDir(project, id, c)
	if e != nil {
		return "", e
	}
	job, e := reserveReceipt(base)
	if e != nil {
		return "", e
	}
	return c.LaunchJob(ctx, project, job, dir, command)
}
func (a *App) RemoteJobs(project, id string) (map[string]string, error) {
	ctx, c, e := a.jobNode(project, id, true)
	if e != nil {
		return nil, e
	}
	base, e := a.receiptDir(project, id, c)
	if e != nil {
		return nil, e
	}
	return trackedJobs(ctx, c, project, base)
}
func (a *App) JobOutput(project, id, job string) (string, error) {
	ctx, c, e := a.jobNode(project, id, true)
	if e != nil {
		return "", e
	}
	return c.JobOutput(ctx, project, job)
}

func (a *App) dialNode(ctx context.Context, h domain.Host, auth transport.Auth, verify func(transport.HostKey) error) (*transport.Client, error) {
	if h.RelayID == "" {
		return transport.Dial(ctx, h, auth, verify)
	}
	a.mu.Lock()
	relay := a.nodes[h.RelayID]
	var c *transport.Client
	if relay != nil && relay.host.RelayID == "" && relay.ctx.Err() == nil {
		c = relay.client
	}
	a.mu.Unlock()
	if c == nil {
		return nil, errors.New("请先接入指定中继，确认家庭端连接已建立")
	}
	return c.DialHome(ctx, h, auth, verify)
}
