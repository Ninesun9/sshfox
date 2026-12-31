package transport_test

import (
	"context"
	"crypto/ed25519"
	"crypto/rand"
	"encoding/pem"
	"errors"
	"golang.org/x/crypto/ssh"
	"io"
	"os"
	"path/filepath"
	"testing"
	"time"

	"sshfoxwin/internal/testserver"
	"sshfoxwin/internal/transport"
)

func TestRejectHostKeyBeforePasswordAuthentication(t *testing.T) {
	s := testserver.Start(t)
	_, err := transport.Dial(context.Background(), s.Host, transport.Auth{Password: "test-password"}, func(k transport.HostKey) error {
		if k.Fingerprint != s.Fingerprint {
			t.Error("指纹与真实服务不一致")
		}
		return errors.New("用户未确认")
	})
	if err == nil {
		t.Fatal("未确认指纹仍然连接")
	}
	if s.AuthenticationAttempts() != 0 {
		t.Fatal("校验主机前已提交凭据")
	}
}
func TestTerminalAndSFTPUseIndependentConnections(t *testing.T) {
	s := testserver.Start(t)
	connect := func() *transport.Client {
		t.Helper()
		c, err := transport.Dial(context.Background(), s.Host, transport.Auth{Password: "test-password"}, func(k transport.HostKey) error {
			if k.Fingerprint != s.Fingerprint {
				return errors.New("指纹不符")
			}
			return nil
		})
		if err != nil {
			t.Fatal(err)
		}
		t.Cleanup(func() { c.Close() })
		return c
	}
	terminalClient := connect()
	fileClient := connect()
	output := make(chan string, 20)
	terminal, err := terminalClient.Terminal(100, 30, func(b []byte) { output <- string(b) })
	if err != nil {
		t.Fatal(err)
	}
	defer terminal.Close()
	if err = terminal.Start(); err != nil {
		t.Fatal(err)
	}
	select {
	case <-output:
	case <-time.After(3 * time.Second):
		t.Fatal("终端无初始输出")
	}
	files, err := fileClient.Files()
	if err != nil {
		t.Fatal(err)
	}
	defer files.Close()
	writer, err := files.CreateExclusive("/中文.txt")
	if err != nil {
		t.Fatal(err)
	}
	io.WriteString(writer, "你好\x00SSHFox")
	writer.Close()
	reader, err := files.Open("/中文.txt")
	if err != nil {
		t.Fatal(err)
	}
	data, err := io.ReadAll(reader)
	reader.Close()
	if err != nil || string(data) != "你好\x00SSHFox" {
		t.Fatal("SFTP 内容不一致", err)
	}
	if _, err = files.CreateExclusive("/中文.txt"); err == nil {
		t.Fatal("独占创建覆盖了已有文件")
	}
	fileClient.Close()
	if err = terminal.Write([]byte("terminal survives\n")); err != nil {
		t.Fatal(err)
	}
	select {
	case got := <-output:
		if got != "terminal survives\n" {
			t.Fatal("回显内容不一致", got)
		}
	case <-time.After(3 * time.Second):
		t.Fatal("SFTP 断开影响了终端")
	}
}
func TestCancelledDialAndWrongPassword(t *testing.T) {
	s := testserver.Start(t)
	ctx, cancel := context.WithCancel(context.Background())
	cancel()
	if _, err := transport.Dial(ctx, s.Host, transport.Auth{}, func(transport.HostKey) error { return nil }); err == nil {
		t.Fatal("已取消仍连接")
	}
	if _, err := transport.Dial(context.Background(), s.Host, transport.Auth{Password: "wrong"}, func(transport.HostKey) error { return nil }); err == nil {
		t.Fatal("错误密码仍连接")
	}
}

func TestEncryptedPrivateKeyAuthentication(t *testing.T) {
	s := testserver.Start(t)
	_, key, err := ed25519.GenerateKey(rand.Reader)
	if err != nil {
		t.Fatal(err)
	}
	signer, err := ssh.NewSignerFromKey(key)
	if err != nil {
		t.Fatal(err)
	}
	s.AuthorizeKey(signer.PublicKey())
	block, err := ssh.MarshalPrivateKeyWithPassphrase(key, "test-only", []byte("key-pass"))
	if err != nil {
		t.Fatal(err)
	}
	keyPath := filepath.Join(t.TempDir(), "id_ed25519")
	os.WriteFile(keyPath, pem.EncodeToMemory(block), 0600)
	h := s.Host
	h.AuthKind = "key"
	h.KeyPath = keyPath
	verify := func(k transport.HostKey) error {
		if k.Fingerprint != s.Fingerprint {
			return errors.New("指纹错误")
		}
		return nil
	}
	if _, err := transport.Dial(context.Background(), h, transport.Auth{Passphrase: "wrong"}, verify); err == nil {
		t.Fatal("错误口令解析了私钥")
	}
	c, err := transport.Dial(context.Background(), h, transport.Auth{Passphrase: "key-pass"}, verify)
	if err != nil {
		t.Fatal(err)
	}
	c.Close()
}
