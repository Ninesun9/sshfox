package main

import (
	"crypto/sha256"
	"encoding/json"
	"errors"
	"fmt"
	"os"
	"path/filepath"
	"unsafe"

	"golang.org/x/sys/windows"
	"sshfoxwin/internal/domain"
	"sshfoxwin/internal/transport"
)

// 自动连接授权与账号、端点、私钥路径及已核对的主机密钥绑定，重命名不影响授权。
func protectLogin(h domain.Host, input []byte, decrypt bool) ([]byte, error) {
	if h.AuthKind != "key" || len(h.TrustedKeys) == 0 || len(input) == 0 || len(input) > 1<<20 {
		return nil, errors.New("需要已验证的密钥会话")
	}
	h.Name = ""
	binding, err := json.Marshal(h)
	if err != nil {
		return nil, err
	}
	return protectData(binding, input, decrypt)
}
func protectData(binding, input []byte, decrypt bool) ([]byte, error) {
	if len(input) == 0 || len(input) > 4<<20 {
		return nil, errors.New("凭据数据大小无效")
	}
	var err error
	entropy := sha256.Sum256(binding)
	salt := windows.DataBlob{Size: 32, Data: &entropy[0]}
	src := windows.DataBlob{Size: uint32(len(input)), Data: &input[0]}
	var dst windows.DataBlob
	if decrypt {
		err = windows.CryptUnprotectData(&src, nil, &salt, 0, nil, windows.CRYPTPROTECT_UI_FORBIDDEN, &dst)
	} else {
		err = windows.CryptProtectData(&src, nil, &salt, 0, nil, windows.CRYPTPROTECT_UI_FORBIDDEN, &dst)
	}
	if err != nil {
		return nil, errors.New("Windows 无法保护或解锁此凭据，请重新授权")
	}
	defer windows.LocalFree(windows.Handle(uintptr(unsafe.Pointer(dst.Data))))
	b := unsafe.Slice(dst.Data, int(dst.Size))
	defer clear(b)
	return append([]byte(nil), b...), nil
}

func (a *App) loginPath(id string) string {
	return filepath.Join(a.loginDir, fmt.Sprintf("%x.dpapi", sha256.Sum256([]byte(id))))
}

func (a *App) AutoHosts() []string {
	ids := []string{}
	for _, h := range a.store.Hosts() {
		if _, err := os.Stat(a.loginPath(h.ID)); err == nil && h.AuthKind == "key" && len(h.TrustedKeys) > 0 {
			ids = append(ids, h.ID)
		}
	}
	return ids
}

func (a *App) ForgetLogin(id string) error {
	a.configMu.Lock()
	defer a.configMu.Unlock()
	return a.removeLogin(id)
}

func (a *App) removeLogin(id string) error {
	err := os.Remove(a.loginPath(id))
	if os.IsNotExist(err) {
		return nil
	}
	return err
}

func (a *App) RememberLogin(sessionID string) error {
	a.configMu.Lock()
	defer a.configMu.Unlock()
	c, err := a.onlineNode(sessionID)
	if err != nil {
		return err
	}
	h, err := a.store.Host(c.host.ID)
	if err != nil || !sameConnection(h, c.host) {
		return errors.New("节点已变化")
	}
	// 前缀允许空口令的私钥也保存自动连接授权。
	plain := append([]byte{1}, c.auth.Passphrase...)
	defer clear(plain)
	enc, err := protectLogin(h, plain, false)
	if err != nil {
		return err
	}
	if err = os.MkdirAll(a.loginDir, 0700); err != nil {
		return err
	}
	tmp, err := os.CreateTemp(a.loginDir, ".new-*")
	if err != nil {
		return err
	}
	defer os.Remove(tmp.Name())
	_, err = tmp.Write(enc)
	closeErr := tmp.Close()
	if err != nil {
		return err
	}
	if closeErr != nil {
		return closeErr
	}
	return os.Rename(tmp.Name(), a.loginPath(h.ID))
}

func (a *App) ConnectSaved(id string) (ConnectResult, error) {
	h, err := a.store.Host(id)
	if err != nil {
		return ConnectResult{}, err
	}
	enc, err := os.ReadFile(a.loginPath(id))
	if err != nil {
		return ConnectResult{}, errors.New("请先解锁此节点")
	}
	plain, err := protectLogin(h, enc, true)
	if err != nil {
		return ConnectResult{}, err
	}
	defer clear(plain)
	if len(plain) < 1 || plain[0] != 1 {
		return ConnectResult{}, errors.New("凭据格式无效")
	}
	return a.connectVerified(h, transport.Auth{Passphrase: string(plain[1:])}, 100, 30, true, true)
}
