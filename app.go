package main

import (
	"context"
	"encoding/base64"
	"errors"
	"fmt"
	"os"
	"path"
	"path/filepath"
	"sort"
	"strings"
	"sync"
	"time"

	"github.com/wailsapp/wails/v2/pkg/runtime"
	"sshfoxwin/internal/domain"
	"sshfoxwin/internal/store"
	"sshfoxwin/internal/transfer"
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
	dataMu     sync.Mutex
	dataCancel context.CancelFunc
	nodes      map[string]*node
	loginDir   string
	ctx        context.Context
	cancel     context.CancelFunc
	store      *store.Store
	configMu   sync.Mutex
	event      func(string, any)
	mu         sync.Mutex
	sessions   map[string]*connection
	pending    map[string]challenge
	transfers  map[string]*transferJob
	jobs       sync.WaitGroup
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

func (a *App) fileService(id string) (*transport.Files, error) {
	c, err := a.session(id)
	if err != nil {
		return nil, err
	}
	c.fileMu.Lock()
	defer c.fileMu.Unlock()
	a.mu.Lock()
	closed := c.closed
	a.mu.Unlock()
	if closed {
		return nil, errors.New("连接已关闭")
	}
	if c.files != nil {
		if c.fileClient.Alive() {
			return c.files, nil
		}
		c.files.Close()
		c.fileClient.Close()
		c.files = nil
		c.fileClient = nil
	}
	host, err := a.store.Host(c.host.ID)
	if err != nil {
		return nil, err
	}
	client, err := a.dialNode(c.ctx, host, c.auth, func(k transport.HostKey) error { return verifyKnown(host, k) })
	if err != nil {
		return nil, err
	}
	stop := context.AfterFunc(c.ctx, func() { client.Close() })
	files, err := client.Files()
	stopped := stop()
	if err == nil && (!stopped || c.ctx.Err() != nil) {
		files.Close()
		client.Close()
		return nil, context.Canceled
	}
	if err != nil {
		client.Close()
		return nil, err
	}
	c.fileClient = client
	c.files = files
	return files, nil
}

type FileEntry struct {
	Name     string `json:"name"`
	Path     string `json:"path"`
	Size     int64  `json:"size"`
	IsDir    bool   `json:"isDir"`
	IsLink   bool   `json:"isLink"`
	Modified string `json:"modified"`
}
type Directory struct {
	Path    string      `json:"path"`
	Entries []FileEntry `json:"entries"`
}

func remotePath(p string) (string, error) {
	if !strings.HasPrefix(p, "/") || strings.ContainsRune(p, 0) {
		return "", errors.New("请输入绝对路径，例如 /home/用户名")
	}
	return path.Clean(p), nil
}
func (a *App) ListDirectory(id, p string) (Directory, error) {
	f, err := a.fileService(id)
	if err != nil {
		return Directory{}, err
	}
	if p == "" {
		p, err = f.Home()
	} else {
		p, err = remotePath(p)
	}
	if err != nil {
		return Directory{}, err
	}
	infos, err := f.ReadDir(p)
	if err != nil {
		return Directory{}, fmt.Errorf("目录读取失败：%w", err)
	}
	result := Directory{Path: p, Entries: []FileEntry{}}
	for _, info := range infos {
		result.Entries = append(result.Entries, FileEntry{info.Name(), path.Join(p, info.Name()), info.Size(), info.IsDir(), info.Mode()&os.ModeSymlink != 0, info.ModTime().Format("2006-01-02 15:04")})
	}
	sort.Slice(result.Entries, func(i, j int) bool {
		x, y := result.Entries[i], result.Entries[j]
		if x.IsDir != y.IsDir {
			return x.IsDir
		}
		return strings.ToLower(x.Name) < strings.ToLower(y.Name)
	})
	return result, nil
}

type TransferInfo struct {
	ID        string `json:"id"`
	SessionID string `json:"sessionID"`
	Name      string `json:"name"`
	Direction string `json:"direction"`
	Total     int64  `json:"total"`
	Done      int64  `json:"done"`
	Status    string `json:"status"`
	Error     string `json:"error,omitempty"`
}
type transferJob struct {
	TransferInfo
	cancel context.CancelFunc
}

func (a *App) transferUpdate(id string, update func(*transferJob)) {
	a.mu.Lock()
	j := a.transfers[id]
	if j == nil {
		a.mu.Unlock()
		return
	}
	update(j)
	info := j.TransferInfo
	a.mu.Unlock()
	a.emit("transfer:update", info)
}
func (a *App) CancelTransfer(id string) {
	a.mu.Lock()
	defer a.mu.Unlock()
	if j := a.transfers[id]; j != nil && j.cancel != nil {
		j.cancel()
	}
}

func (a *App) UploadFile(id, dir string) (string, error) {
	if _, err := a.session(id); err != nil {
		return "", err
	}
	dir, err := remotePath(dir)
	if err != nil {
		return "", err
	}
	local, err := runtime.OpenFileDialog(a.ctx, runtime.OpenDialogOptions{Title: "选择要上传的文件"})
	if err != nil || local == "" {
		return "", err
	}
	info, err := os.Stat(local)
	if err != nil {
		return "", err
	}
	if !info.Mode().IsRegular() {
		return "", errors.New("当前只支持上传普通文件")
	}
	return a.startTransfer(id, "upload", filepath.Base(local), info.Size(), func(ctx context.Context, f *transport.Files, progress func(int64), cleanup func(string)) error {
		return upload(ctx, f, local, path.Join(dir, filepath.Base(local)), progress, cleanup)
	})
}
func (a *App) DownloadFile(id, remote string) (string, error) {
	remote, err := remotePath(remote)
	if err != nil {
		return "", err
	}
	f, err := a.fileService(id)
	if err != nil {
		return "", err
	}
	info, err := f.Lstat(remote)
	if err != nil {
		return "", err
	}
	if !info.Mode().IsRegular() {
		return "", errors.New("当前只支持下载普通文件，不跟随符号链接")
	}
	local, err := runtime.SaveFileDialog(a.ctx, runtime.SaveDialogOptions{Title: "保存下载文件", DefaultFilename: info.Name()})
	if err != nil || local == "" {
		return "", err
	}
	return a.startTransfer(id, "download", info.Name(), info.Size(), func(ctx context.Context, f *transport.Files, progress func(int64), _ func(string)) error {
		return download(ctx, f, remote, local, progress)
	})
}

func (a *App) startTransfer(sessionID, direction, name string, total int64, run func(context.Context, *transport.Files, func(int64), func(string)) error) (string, error) {
	c, err := a.session(sessionID)
	if err != nil {
		return "", err
	}
	c.fileMu.Lock()
	auth := c.auth
	hostID := c.host.ID
	c.fileMu.Unlock()
	host, err := a.store.Host(hostID)
	if err != nil {
		return "", err
	}
	id := domain.NewID()
	ctx, cancel := context.WithCancel(a.ctx)
	a.mu.Lock()
	if c.closed {
		a.mu.Unlock()
		cancel()
		return "", errors.New("连接已关闭")
	}
	if a.ctx.Err() != nil {
		a.mu.Unlock()
		cancel()
		return "", context.Canceled
	}
	a.jobs.Add(1)
	a.transfers[id] = &transferJob{TransferInfo: TransferInfo{ID: id, SessionID: sessionID, Name: name, Direction: direction, Total: total, Status: "running"}, cancel: cancel}
	a.mu.Unlock()
	go func() {
		defer a.jobs.Done()
		defer cancel()
		// 传输持有自己的凭据快照，关闭终端后仍可短暂用于清理半成品。
		cleanup := func(temp string) {
			cleanupCtx, cleanupCancel := context.WithTimeout(context.Background(), 5*time.Second)
			defer cleanupCancel()
			client, e := a.dialNode(cleanupCtx, host, auth, func(k transport.HostKey) error { return verifyKnown(host, k) })
			if e != nil {
				return
			}
			defer client.Close()
			stop := context.AfterFunc(cleanupCtx, func() { client.Close() })
			defer stop()
			files, e := client.Files()
			if e == nil {
				defer files.Close()
				files.Remove(temp)
			}
		}
		a.transferUpdate(id, func(*transferJob) {})
		client, err := a.dialNode(ctx, host, auth, func(k transport.HostKey) error { return verifyKnown(host, k) })
		if err == nil {
			stop := context.AfterFunc(ctx, func() { client.Close() })
			files, fileErr := client.Files()
			err = fileErr
			if err == nil {
				err = run(ctx, files, func(done int64) { a.transferUpdate(id, func(j *transferJob) { j.Done = done }) }, cleanup)
				files.Close()
			}
			stop()
			client.Close()
		}
		a.transferUpdate(id, func(j *transferJob) {
			j.cancel = nil
			if err == nil {
				j.Status = "completed"
			} else if ctx.Err() != nil {
				j.Status = "cancelled"
			} else {
				j.Status = "failed"
				j.Error = err.Error()
			}
		})
	}()
	return id, nil
}

func upload(ctx context.Context, f *transport.Files, local, remote string, progress func(int64), cleanup func(string)) error {
	if _, err := f.Lstat(remote); err == nil {
		return errors.New("远端已有同名文件，请先重命名本地文件后上传")
	} else if !os.IsNotExist(err) {
		return err
	}
	source, err := os.Open(local)
	if err != nil {
		return err
	}
	defer source.Close()
	temp := path.Join(path.Dir(remote), "."+path.Base(remote)+".sshfox-part-"+domain.NewID())
	target, err := f.CreateExclusive(temp)
	if err != nil {
		return err
	}
	committed := false
	defer func() {
		if !committed {
			if err := f.Remove(temp); err != nil && !os.IsNotExist(err) && cleanup != nil {
				cleanup(temp)
			}
		}
	}()
	_, err = transfer.Copy(ctx, target, source, progress)
	closeErr := target.Close()
	if err != nil {
		return err
	}
	if closeErr != nil {
		return closeErr
	}
	if err = ctx.Err(); err != nil {
		return err
	}
	// 使用 SFTP 标准 Rename：目标存在时必须失败，不用会覆盖的 PosixRename 扩展。
	if err = f.Rename(temp, remote); err != nil {
		return err
	}
	committed = true
	return nil
}
func download(ctx context.Context, f *transport.Files, remote, local string, progress func(int64)) error {
	source, err := f.Open(remote)
	if err != nil {
		return err
	}
	defer source.Close()
	target, err := os.CreateTemp(filepath.Dir(local), ".sshfox-download-*")
	if err != nil {
		return err
	}
	defer os.Remove(target.Name())
	_, err = transfer.Copy(ctx, target, source, progress)
	if err == nil {
		err = target.Sync()
	}
	closeErr := target.Close()
	if err != nil {
		return err
	}
	if closeErr != nil {
		return closeErr
	}
	if err = ctx.Err(); err != nil {
		return err
	}
	return os.Rename(target.Name(), local)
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
