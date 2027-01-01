package main

import (
	"context"
	"errors"
	"github.com/wailsapp/wails/v2/pkg/runtime"
	"os"
	"path"
	"path/filepath"
	"sshfoxwin/internal/domain"
	"sshfoxwin/internal/transfer"
	"sshfoxwin/internal/transport"
	"time"
)

type TransferInfo struct {
	Order     uint64 `json:"order"`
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
	if j.Status != "running" {
		a.transferOrder++
		j.Order = a.transferOrder
		info.Order = j.Order
		a.completed = append(a.completed, id)
		if len(a.completed) > 20 {
			delete(a.transfers, a.completed[0])
			a.completed = a.completed[1:]
		}
	}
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
		return uploadVersion(ctx, f, local, path.Join(dir, filepath.Base(local)), info, progress, cleanup)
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
		return downloadVersion(ctx, f, remote, local, info, progress)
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
	a.transferOrder++
	a.transfers[id] = &transferJob{TransferInfo: TransferInfo{Order: a.transferOrder, ID: id, SessionID: sessionID, Name: name, Direction: direction, Total: total, Status: "running"}, cancel: cancel}
	a.mu.Unlock()
	go func() {
		defer a.jobs.Done()
		defer cancel()
		// 传输持有自己的凭据快照，关闭终端后仍可短暂用于清理半成品。
		cleanup := func(temp string) {
			a.cleanupPartial(host, auth, temp)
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

func uploadVersion(ctx context.Context, f *transport.Files, local, remote string, expected os.FileInfo, progress func(int64), cleanup func(string)) error {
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
	if err = checkSource(expected, source.Stat); err != nil {
		return err
	}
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
	n, err := transfer.Copy(ctx, target, source, progress)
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
	if n != expected.Size() {
		return errChanged
	}
	if err = checkSource(expected, source.Stat); err != nil {
		return err
	}
	if item, e := f.Lstat(temp); e != nil {
		return e
	} else if !item.Mode().IsRegular() || item.Size() != n {
		return errChanged
	}
	// 使用 SFTP 标准 Rename：目标存在时必须失败，不用会覆盖的 PosixRename 扩展。
	if err = ctx.Err(); err != nil {
		return err
	}
	if err = f.Rename(temp, remote); err != nil {
		return err
	}
	committed = true
	return nil
}
func downloadVersion(ctx context.Context, f *transport.Files, remote, local string, expected os.FileInfo, progress func(int64)) error {
	stat := func() (os.FileInfo, error) { return f.Lstat(remote) }
	if err := checkSource(expected, stat); err != nil {
		return err
	}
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
	n, err := transfer.Copy(ctx, target, source, progress)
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
	if n != expected.Size() {
		return errChanged
	}
	if err = checkSource(expected, stat); err != nil {
		return err
	}
	if err = ctx.Err(); err != nil {
		return err
	}
	return os.Rename(target.Name(), local)
}

var errChanged = errors.New("文件大小或修改时间发生变化，已停止传输，请刷新后重试")

func checkSource(expected os.FileInfo, stat func() (os.FileInfo, error)) error {
	current, err := stat()
	if err != nil {
		return err
	}
	if !current.Mode().IsRegular() || current.Size() != expected.Size() || !current.ModTime().Equal(expected.ModTime()) {
		return errChanged
	}
	return nil
}

// 取消会关闭传输连接。独立连接仅用于清理本次创建的临时文件。
func (a *App) cleanupPartial(host domain.Host, auth transport.Auth, temp string) {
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
