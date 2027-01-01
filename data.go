package main

import (
	"context"
	"crypto/sha256"
	"encoding/hex"
	"errors"
	"fmt"
	"github.com/wailsapp/wails/v2/pkg/runtime"
	"golang.org/x/sys/windows"
	"io"
	"os"
	"path"
	"path/filepath"
	"slices"
	"sshfoxwin/internal/domain"
	"sshfoxwin/internal/store"
	"sshfoxwin/internal/transfer"
	"sshfoxwin/internal/transport"
	"time"
)

func (a *App) SaveDataset(project string, d store.Dataset) (store.Dataset, error) {
	a.configMu.Lock()
	defer a.configMu.Unlock()
	return a.store.SaveData(project, d)
}

func (a *App) dataset(project, id string) (store.Dataset, error) {
	for _, p := range a.Projects() {
		if p.ID == project {
			for _, d := range p.Data {
				if d.ID == id {
					return d, nil
				}
			}
		}
	}
	return store.Dataset{}, errors.New("找不到项目数据")
}

// 独立 SFTP 连接便于超时和撤销，不中断控制连接。
func (a *App) dataSession(ctx context.Context, project, id string, fn func(*transport.Files) error) error {
	return a.withDataNode(ctx, project, id, func(f *transport.Files, _ *node) error { return fn(f) })
}

func (a *App) withDataNode(ctx context.Context, project, id string, fn func(*transport.Files, *node) error) error {
	if e := a.store.Authorize(project, id, true); e != nil {
		return e
	}
	n, e := a.onlineNode(id)
	if e != nil {
		return e
	}
	child, cancel := context.WithCancel(ctx)
	defer cancel()
	stop := context.AfterFunc(n.ctx, cancel)
	defer stop()
	client, e := a.dialNode(child, n.host, n.auth, func(k transport.HostKey) error { return verifyKnown(n.host, k) })
	if e != nil {
		return e
	}
	defer client.Close()
	abort := context.AfterFunc(child, func() { client.Close() })
	defer abort()
	f, e := client.Files()
	if e != nil {
		return e
	}
	defer f.Close()
	return fn(f, n)
}

func readData(ctx context.Context, f *transport.Files, file string, out io.Writer) (string, int64, error) {
	info, e := f.Lstat(file)
	if e != nil {
		return "", 0, e
	}
	if !info.Mode().IsRegular() {
		return "", 0, errors.New("仅支持普通文件，请先导出数据库快照")
	}
	r, e := f.Open(file)
	if e != nil {
		return "", 0, e
	}
	defer r.Close()
	h := sha256.New()
	n, e := transfer.Copy(ctx, io.MultiWriter(out, h), r, func(int64) {})
	if e != nil {
		return "", 0, e
	}
	if n != info.Size() {
		return "", 0, errors.New("文件在读取中变化")
	}
	return hex.EncodeToString(h.Sum(nil)), n, nil
}

func dataDirectory(f *transport.Files, project, id string, create bool) (string, error) {
	home, e := f.Home()
	if e != nil {
		return "", e
	}
	for _, s := range []string{".sshfox", "projects", project, "data", id} {
		home = path.Join(home, s)
		info, e := f.Lstat(home)
		if create && os.IsNotExist(e) {
			if e = f.Mkdir(home); e != nil {
				return "", e
			}

			info, e = f.Lstat(home)
		}
		if e != nil {
			return "", e
		}
		if !info.IsDir() {
			return "", errors.New("副本目录异常，拒绝跟随链接")
		}
	}
	if create {
		if err := f.Private(home); err != nil {
			return "", err
		}
	}
	return home, nil
}

func replicate(ctx context.Context, src, dst *transport.Files, project string, d store.Dataset, digest string, size int64, cleanup func(string)) error {
	dir, e := dataDirectory(dst, project, d.ID, true)
	if e != nil {
		return e
	}
	dest := path.Join(dir, digest)
	verify := func(p string) error {
		sum, n, e := readData(ctx, dst, p, io.Discard)
		if e != nil {
			return e
		}
		if sum != digest || n != size {
			return errors.New("读回校验失败，未覆盖已有副本")
		}
		return nil
	}
	if _, e = dst.Lstat(dest); e == nil {
		return verify(dest)
	} else if !os.IsNotExist(e) {
		return e
	}
	tmp := path.Join(dir, ".part-"+domain.NewID())
	w, e := dst.CreateExclusive(tmp)
	if e != nil {
		return e
	}
	committed := false
	defer func() {
		if !committed {
			if e := dst.Remove(tmp); e != nil && !os.IsNotExist(e) {
				cleanup(tmp)
			}
		}
	}()
	sum, n, e := readData(ctx, src, d.Path, w)
	closed := w.Close()
	if e != nil {
		return e
	}
	if closed != nil {
		return closed
	}
	if sum != digest || n != size {
		return errors.New("源版本发生变化，请重新同步")
	}
	if e = verify(tmp); e != nil {
		return e
	}
	if e = ctx.Err(); e != nil {
		return e
	}
	e = dst.Rename(tmp, dest)
	committed = e == nil
	return e
}

func (a *App) CancelDataTransfer() {
	a.dataMu.Lock()
	defer a.dataMu.Unlock()
	if a.dataCancel != nil {
		a.dataCancel()
	}
}

func (a *App) startDataTransfer() (context.Context, func(), error) {
	a.dataMu.Lock()
	defer a.dataMu.Unlock()
	if a.dataCancel != nil {
		return nil, nil, errors.New("已有数据传输正在执行")
	}
	ctx, cancel := context.WithTimeout(a.ctx, 30*time.Minute)
	a.dataCancel = cancel
	return ctx, func() { cancel(); a.dataMu.Lock(); a.dataCancel = nil; a.dataMu.Unlock() }, nil
}

func (a *App) SyncDataset(project, id string) (map[string]string, error) {
	d, e := a.dataset(project, id)
	if e != nil {
		return nil, e
	}
	if len(d.Targets) == 0 {
		return nil, errors.New("请先选择副本节点")
	}
	ctx, finish, startErr := a.startDataTransfer()
	if startErr != nil {
		return nil, startErr
	}
	defer finish()
	results := map[string]string{}
	e = a.dataSession(ctx, project, d.Source, func(src *transport.Files) error {
		digest, size, err := readData(ctx, src, d.Path, io.Discard)
		if err != nil {
			return err
		}
		for _, target := range d.Targets {
			if ctx.Err() != nil {
				results[target] = "已取消或超时"
				continue
			}
			err = a.withDataNode(ctx, project, target, func(dst *transport.Files, original *node) error {
				now, e := a.dataset(project, id)
				if e != nil || !slices.Contains(now.Targets, target) {
					return errors.New("目标已撤销")
				}
				if e = a.store.Authorize(project, d.Source, true); e != nil {
					return e
				}
				if e = replicate(ctx, src, dst, project, d, digest, size, func(tmp string) {
					// 清理仅允许重连本次写入所用的节点，避免同一编号已指向其他主机。
					if n, err := a.onlineNode(target); err == nil && n == original && a.store.Authorize(project, target, true) == nil {
						a.cleanupPartial(n.host, n.auth, tmp)
					}
				}); e != nil {
					return e
				}
				return a.store.RecordCopy(project, id, store.Replica{Host: target, Digest: digest, Bytes: size, Checked: time.Now().UnixMilli()})
			})
			if err != nil {
				results[target] = "失败 · " + err.Error()
			} else {
				results[target] = fmt.Sprintf("已校验 · %d 字节 · %s", size, digest[:12])
			}
		}
		return nil
	})
	return results, e
}

func (a *App) ExportReplica(project, owner, id, host, digest string) error {
	if e := a.store.CanExport(project, owner, id, host, digest); e != nil {
		return e
	}
	local, e := runtime.SaveFileDialog(a.ctx, runtime.SaveDialogOptions{Title: "导出已验证版本到本机新文件", DefaultFilename: "snapshot-" + digest[:12] + ".bin"})
	if e != nil || local == "" {
		return e
	}
	return a.exportSnapshot(project, owner, id, host, digest, local)
}

func (a *App) exportSnapshot(project, owner, id, host, digest, local string) error {
	ctx, finish, startErr := a.startDataTransfer()
	if startErr != nil {
		return startErr
	}
	defer finish()
	return a.dataSession(ctx, owner, host, func(f *transport.Files) error {
		if e := a.store.CanExport(project, owner, id, host, digest); e != nil {
			return e
		}
		dir, e := dataDirectory(f, owner, id, false)
		if e != nil {
			return e
		}
		out, e := os.CreateTemp(filepath.Dir(local), ".sshfox-restore-*")
		if e != nil {
			return e
		}
		defer os.Remove(out.Name())
		sum, _, e := readData(ctx, f, path.Join(dir, digest), out)
		if e == nil {
			e = out.Sync()
		}
		closeErr := out.Close()
		if e != nil {
			return e
		}
		if closeErr != nil {
			return closeErr
		}
		if sum != digest {
			return errors.New("副本内容已变，拒绝导出")
		}
		if e = ctx.Err(); e != nil {
			return e
		}
		if e = a.store.CanExport(project, owner, id, host, digest); e != nil {
			return e
		}
		return publishNew(out.Name(), local)
	})
}

// Windows 同目录发布，无替换标志，目标已存在时失败。
func publishNew(from, to string) error {
	src, e := windows.UTF16PtrFromString(from)
	if e != nil {
		return e
	}
	dst, e := windows.UTF16PtrFromString(to)
	if e != nil {
		return e
	}
	return windows.MoveFile(src, dst)
}
