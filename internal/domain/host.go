package domain

import (
	"crypto/rand"
	"encoding/hex"
	"errors"
	"strings"
)

type Host struct {
	ID          string            `json:"id"`
	Name        string            `json:"name"`
	Address     string            `json:"address"`
	Port        int               `json:"port"`
	Username    string            `json:"username"`
	AuthKind    string            `json:"authKind"`
	KeyPath     string            `json:"keyPath,omitempty"`
	RelayID     string            `json:"relayID,omitempty"`
	TrustedKeys map[string]string `json:"trustedKeys,omitempty"`
}

func NewID() string {
	var b [16]byte
	if _, err := rand.Read(b[:]); err != nil {
		panic(err)
	}
	return hex.EncodeToString(b[:])
}

func (h *Host) Validate() error {
	h.Name = strings.TrimSpace(h.Name)
	h.Address = strings.TrimSpace(h.Address)
	h.Username = strings.TrimSpace(h.Username)
	if h.Name == "" || h.Address == "" || h.Username == "" {
		return errors.New("请填写名称、地址和用户名")
	}
	if strings.ContainsAny(h.Address, "\x00\r\n/ ") || strings.ContainsAny(h.Username, "\x00\r\n") {
		return errors.New("地址或用户名含无效字符")
	}
	if h.RelayID != "" && (h.RelayID == h.ID || h.Address != "127.0.0.1" || h.Port < 1024) {
		return errors.New("家庭中继仅允许回环地址与非特权端口")
	}
	if h.Port < 1 || h.Port > 65535 {
		return errors.New("端口应在 1 到 65535 之间")
	}
	if h.AuthKind != "password" && h.AuthKind != "key" {
		return errors.New("请选择密码或私钥认证")
	}
	if h.AuthKind == "key" && strings.TrimSpace(h.KeyPath) == "" {
		return errors.New("请选择私钥文件")
	}
	return nil
}
