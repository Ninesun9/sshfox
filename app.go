package main

import (
	"context"
	"encoding/base64"
	"errors"
	"fmt"
	"path/filepath"
	"sync"
	"time"

	"github.com/wailsapp/wails/v2/pkg/runtime"
	"sshfoxwin/internal/domain"
	"sshfoxwin/internal/store"
	"sshfoxwin/internal/transport"
)

type connection struct {
	ctx        context.Context
	cancel     context.CancelFunc
	host       domain.Host
	auth       transport.Auth
	client     *transport.Client
	terminal   *transport.Terminal
	fileMu     sync.Mutex
	fileClient *transport.Client
	files      *transport.Files
	started    bool
	closed     bool
}

type challenge struct {
	host    domain.Host
	key     transport.HostKey
	expires time.Time
}
type App struct {
	nodeVersion   uint64
	dataMu        sync.Mutex
	dataCancel    context.CancelFunc
	nodes         map[string]*node
	loginDir      string
	ctx           context.Context
	cancel        context.CancelFunc
	store         *store.Store
	configMu      sync.Mutex
	event         func(string, any)
	mu            sync.Mutex
	sessions      map[string]*connection
	pending       map[string]challenge
	transferOrder uint64
	completed     []string
	transfers     map[string]*transferJob
	jobs          sync.WaitGroup
}

func NewApp(config string) *App {
	ctx, cancel := context.WithCancel(context.Background())
	return &App{nodes: make(map[string]*node), loginDir: filepath.Join(filepath.Dir(config), "logins"), ctx: ctx, cancel: cancel, store: store.Open(config), sessions: map[string]*connection{}, pending: map[string]challenge{}, transfers: map[string]*transferJob{}}
}

func (a *App) startup(ctx context.Context) {
	a.cancel()
	a.ctx, a.cancel = context.WithCancel(ctx)
	a.event = func(name string, payload any) { runtime.EventsEmit(a.ctx, name, payload) }
}
func (a *App) shutdown(context.Context) {
	a.cancel()
	a.mu.Lock()
	for _, n := range a.nodes {
		n.cancel()
	}
	ids := make([]string, 0, len(a.sessions))
	for id := range a.sessions {
		ids = append(ids, id)
	}
	a.mu.Unlock()
	for _, id := range ids {
		a.CloseTerminal(id)
	}
	done := make(chan struct{})
	go func() { a.jobs.Wait(); close(done) }()
	select {
	case <-done:
	case <-time.After(6 * time.Second):
	}
}
func (a *App) emit(event string, payload any) {
	if a.event != nil {
		a.event(event, payload)
	}
}

type AppState struct {
	Hosts     []domain.Host  `json:"hosts"`
	Warning   string         `json:"warning"`
	Version   string         `json:"version"`
	Sessions  []SessionInfo  `json:"sessions"`
	Transfers []TransferInfo `json:"transfers"`
}

type SessionInfo struct {
	ID      string `json:"id"`
	HostID  string `json:"hostID"`
	Started bool   `json:"started"`
}

func (a *App) GetState() AppState {
	result := AppState{Hosts: a.store.Hosts(), Warning: a.store.Warning(), Version: "0.1.0", Sessions: []SessionInfo{}, Transfers: []TransferInfo{}}
	a.mu.Lock()
	defer a.mu.Unlock()
	for id, c := range a.sessions {
		if !c.closed {
			result.Sessions = append(result.Sessions, SessionInfo{id, c.host.ID, c.started})
		}
	}
	for _, job := range a.transfers {
		result.Transfers = append(result.Transfers, job.TransferInfo)
	}
	return result
}

func (a *App) SaveHost(h domain.Host) (domain.Host, error) {
	a.configMu.Lock()
	defer a.configMu.Unlock()
	old, _ := a.store.Host(h.ID)
	saved, err := a.store.Save(h)
	if err != nil {
		return saved, err
	}
	if old.ID != "" && !sameConnection(old, saved) {
		a.closeHost(old.ID)
		if err := a.removeLogin(old.ID); err != nil {
			return saved, err
		}
	}
	return saved, nil
}
func (a *App) DeleteHost(id string) error {
	a.configMu.Lock()
	defer a.configMu.Unlock()
	if err := a.store.Delete(id); err != nil {
		return err
	}
	a.closeHost(id)
	return a.removeLogin(id)
}
func (a *App) ResetHostKey(id string) error {
	a.configMu.Lock()
	defer a.configMu.Unlock()
	if err := a.store.ResetTrust(id); err != nil {
		return err
	}
	a.closeHost(id)
	return a.removeLogin(id)
}
func (a *App) closeHost(hostID string) {
	a.DisconnectNode(hostID)
	a.mu.Lock()
	ids := []string{}
	for id, c := range a.sessions {
		if c.host.ID == hostID {
			ids = append(ids, id)
		}
	}
	for token, c := range a.pending {
		if c.host.ID == hostID {
			delete(a.pending, token)
		}
	}
	a.mu.Unlock()
	for _, id := range ids {
		a.CloseTerminal(id)
	}
}

func (a *App) ChoosePrivateKey() (string, error) {
	return runtime.OpenFileDialog(a.ctx, runtime.OpenDialogOptions{Title: "选择 SSH 私钥文件", ShowHiddenFiles: true})
}

type ConnectResult struct {
	Status      string `json:"status"`
	SessionID   string `json:"sessionID,omitempty"`
	Token       string `json:"token,omitempty"`
	Algorithm   string `json:"algorithm,omitempty"`
	Fingerprint string `json:"fingerprint,omitempty"`
}

func verifyKnown(host domain.Host, key transport.HostKey) error {
	known := host.TrustedKeys[key.Algorithm]
	if known == "" {
		return errors.New("尚未信任服务器提供的主机密钥，请从终端重新连接并核对指纹")
	}
	if known != key.Fingerprint {
		return fmt.Errorf("主机身份已变化，已拒绝连接。已保存：%s；本次：%s。请先通过可信渠道核对服务器，确认后再重置指纹", known, key.Fingerprint)
	}
	return nil
}

func (a *App) ConnectHost(hostID string, auth transport.Auth, cols, rows int) (ConnectResult, error) {
	host, err := a.store.Host(hostID)
	if err != nil {
		return ConnectResult{}, err
	}
	return a.connectVerified(host, auth, cols, rows, false, false)
}
func (a *App) connectVerified(host domain.Host, auth transport.Auth, cols, rows int, saved, background bool) (ConnectResult, error) {
	hostID := host.ID
	var unknown *transport.HostKey
	client, err := a.dialNode(a.ctx, host, auth, func(key transport.HostKey) error {
		if !saved && host.TrustedKeys[key.Algorithm] == "" {
			unknown = &key
			return errors.New("请先核对主机指纹")
		}
		return verifyKnown(host, key)
	})
	if unknown != nil {
		token := domain.NewID()
		a.mu.Lock()
		for id, c := range a.pending {
			if time.Now().After(c.expires) {
				delete(a.pending, id)
			}
		}
		a.pending[token] = challenge{host, *unknown, time.Now().Add(5 * time.Minute)}
		a.mu.Unlock()
		return ConnectResult{Status: "trust_required", Token: token, Algorithm: unknown.Algorithm, Fingerprint: unknown.Fingerprint}, nil
	}
	if err != nil {
		return ConnectResult{}, err
	}
	if background {
		a.configMu.Lock()
		defer a.configMu.Unlock()
		current, e := a.store.Host(hostID)
		if e != nil || !sameConnection(host, current) || a.ctx.Err() != nil {
			client.Close()
			return ConnectResult{}, errors.New("节点配置已变化")
		}
		return a.attachNode(host, auth, client), nil
	}
	id := domain.NewID()
	terminal, err := client.Terminal(cols, rows, func(data []byte) {
		a.emit("terminal:data", map[string]string{"id": id, "data": base64.StdEncoding.EncodeToString(data)})
	})
	if err != nil {
		client.Close()
		return ConnectResult{}, err
	}
	a.configMu.Lock()
	defer a.configMu.Unlock()
	current, err := a.store.Host(hostID)
	if err != nil || !sameConnection(host, current) || a.ctx.Err() != nil {
		terminal.Close()
		client.Close()
		return ConnectResult{}, errors.New("连接过程中主机配置已改变或连接已取消，请重试")
	}
	sessionCtx, cancel := context.WithCancel(a.ctx)
	a.mu.Lock()
	a.sessions[id] = &connection{ctx: sessionCtx, cancel: cancel, host: host, auth: auth, client: client, terminal: terminal}
	a.mu.Unlock()
	return ConnectResult{Status: "connected", SessionID: id}, nil
}
func sameConnection(a, b domain.Host) bool {
	if a.RelayID != b.RelayID || a.Address != b.Address || a.Port != b.Port || a.Username != b.Username || a.AuthKind != b.AuthKind || a.KeyPath != b.KeyPath || len(a.TrustedKeys) != len(b.TrustedKeys) {
		return false
	}
	for k, v := range a.TrustedKeys {
		if b.TrustedKeys[k] != v {
			return false
		}
	}
	return true
}

func (a *App) ConfirmHostKey(token string) error {
	a.configMu.Lock()
	defer a.configMu.Unlock()
	a.mu.Lock()
	c, ok := a.pending[token]
	delete(a.pending, token)
	a.mu.Unlock()
	if !ok || time.Now().After(c.expires) {
		return errors.New("指纹确认已过期，请重新连接")
	}
	return a.store.Trust(c.host, c.key.Algorithm, c.key.Fingerprint)
}

func (a *App) session(id string) (*connection, error) {
	a.mu.Lock()
	defer a.mu.Unlock()
	c := a.sessions[id]
	if c == nil || c.closed {
		return nil, errors.New("终端连接已关闭，请重新连接")
	}
	return c, nil
}
func (a *App) StartTerminal(id string) error {
	a.mu.Lock()
	c := a.sessions[id]
	if c == nil || c.started || c.closed {
		a.mu.Unlock()
		return errors.New("终端不存在或已启动")
	}
	c.started = true
	a.mu.Unlock()
	if err := c.terminal.Start(); err != nil {
		a.closeTerminal(id, "服务器未能启动终端："+err.Error())
		return err
	}
	go func() {
		err := c.terminal.Wait()
		message := "连接已结束"
		if err != nil {
			message = "连接已结束：" + err.Error()
		}
		a.closeTerminal(id, message)
	}()
	return nil
}
func (a *App) TerminalInput(id, data string) error {
	if len(data) > 2*1024*1024 {
		return errors.New("单次输入过大")
	}
	c, err := a.session(id)
	if err != nil {
		return err
	}
	b, err := base64.StdEncoding.DecodeString(data)
	if err != nil {
		return err
	}
	return c.terminal.Write(b)
}
func (a *App) ResizeTerminal(id string, cols, rows int) error {
	c, err := a.session(id)
	if err != nil {
		return err
	}
	return c.terminal.Resize(cols, rows)
}
func (a *App) CloseTerminal(id string) {
	a.closeTerminal(id, "连接已关闭")
}
func (a *App) closeTerminal(id, message string) {
	a.mu.Lock()
	c := a.sessions[id]
	if c == nil {
		a.mu.Unlock()
		return
	}
	c.closed = true
	c.cancel()
	delete(a.sessions, id)
	for _, j := range a.transfers {
		if j.SessionID == id && j.cancel != nil {
			j.cancel()
		}
	}
	a.mu.Unlock()
	a.emit("terminal:closed", map[string]string{"id": id, "message": message})
	c.client.Close()
	c.terminal.Close()
	c.fileMu.Lock()
	if c.fileClient != nil {
		c.fileClient.Close()
	}
	if c.files != nil {
		c.files.Close()
	}
	c.auth = transport.Auth{}
	c.fileMu.Unlock()
}

// SampleResources 仅使用当前已认证的终端连接。
func (a *App) SampleResources(id string) (transport.Resources, error) {
	c, err := a.session(id)
	if err != nil {
		return transport.Resources{}, err
	}
	return c.client.Sample(c.ctx)
}

func (a *App) Projects() []store.Project { return a.store.Projects() }
func (a *App) SaveProject(p store.Project) (store.Project, error) {
	a.configMu.Lock()
	defer a.configMu.Unlock()
	return a.store.SaveProject(p)
}
