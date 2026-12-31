package transport

import (
	"context"
	"errors"
	"fmt"
	"io"
	"net"
	"os"
	"strconv"
	"sync"
	"time"

	"github.com/pkg/sftp"
	"golang.org/x/crypto/ssh"
	"sshfoxwin/internal/domain"
)

type Auth struct {
	Password   string `json:"password"`
	Passphrase string `json:"passphrase"`
}

type HostKey struct {
	Algorithm   string `json:"algorithm"`
	Fingerprint string `json:"fingerprint"`
}

type Client struct {
	sampling sync.Mutex
	previous counters
	ssh      *ssh.Client
	done     chan struct{}
}

// 校验发生在密码/私钥认证之前；不使用跳过主机校验的回调。
func Dial(ctx context.Context, host domain.Host, auth Auth, verify func(HostKey) error) (*Client, error) {
	if host.RelayID != "" {
		return nil, errors.New("家庭节点必须经指定中继连接")
	}
	return dialUsing(ctx, host, auth, verify, (&net.Dialer{}).DialContext)
}

func dialUsing(ctx context.Context, host domain.Host, auth Auth, verify func(HostKey) error, dial func(context.Context, string, string) (net.Conn, error)) (*Client, error) {
	if err := host.Validate(); err != nil {
		return nil, err
	}
	if verify == nil {
		return nil, errors.New("缺少主机指纹校验")
	}
	var method ssh.AuthMethod
	if host.AuthKind == "key" {
		f, err := os.Open(host.KeyPath)
		if err != nil {
			return nil, fmt.Errorf("无法读取私钥：%w", err)
		}
		b, err := io.ReadAll(io.LimitReader(f, 4*1024*1024+1))
		f.Close()
		if err != nil || len(b) > 4*1024*1024 {
			return nil, errors.New("私钥读取失败或文件过大")
		}
		var signer ssh.Signer
		if auth.Passphrase != "" {
			signer, err = ssh.ParsePrivateKeyWithPassphrase(b, []byte(auth.Passphrase))
		} else {
			signer, err = ssh.ParsePrivateKey(b)
		}
		clear(b)
		if err != nil {
			return nil, fmt.Errorf("私钥解析失败（加密私钥请填写口令）：%w", err)
		}
		method = ssh.PublicKeys(signer)
	} else {
		method = ssh.Password(auth.Password)
	}
	config := &ssh.ClientConfig{
		User: host.Username, Auth: []ssh.AuthMethod{method},
		HostKeyCallback: func(_ string, _ net.Addr, key ssh.PublicKey) error {
			return verify(HostKey{Algorithm: key.Type(), Fingerprint: ssh.FingerprintSHA256(key)})
		},
		ClientVersion: "SSH-2.0-SSHFox_Windows",
		AuthCallback: func(info *ssh.ClientAuthContext) (ssh.AuthMethod, error) {
			if host.AuthKind == "key" && len(info.AllowedMethods) == 1 && info.AllowedMethods[0] == "password" && len(info.TriedMethods) == 1 {
				return nil, errors.New("服务器当前仅允许密码认证，请检查服务端公钥登录设置")
			}
			return nil, nil
		},
	}
	address := net.JoinHostPort(host.Address, strconv.Itoa(host.Port))
	dialCtx, cancel := context.WithTimeout(ctx, 20*time.Second)
	defer cancel()
	conn, err := dial(dialCtx, "tcp", address)
	if err != nil {
		return nil, fmt.Errorf("无法连接 SSH：%w", err)
	}
	deadline, _ := dialCtx.Deadline()
	conn.SetDeadline(deadline)
	stop := context.AfterFunc(dialCtx, func() { conn.Close() })
	sshConn, channels, requests, err := ssh.NewClientConn(conn, address, config)
	stopped := stop()
	if err != nil {
		conn.Close()
		return nil, fmt.Errorf("SSH 连接失败：%w", err)
	}
	if !stopped || dialCtx.Err() != nil {
		sshConn.Close()
		return nil, context.Canceled
	}
	conn.SetDeadline(time.Time{})
	client := &Client{ssh: ssh.NewClient(sshConn, channels, requests), done: make(chan struct{})}
	go func() { client.ssh.Wait(); close(client.done) }()
	return client, nil
}

func (c *Client) Alive() bool {
	select {
	case <-c.done:
		return false
	default:
		return true
	}
}

func (c *Client) Close() error { return c.ssh.Close() }

type Terminal struct {
	session   *ssh.Session
	input     io.WriteCloser
	writeMu   sync.Mutex
	closeOnce sync.Once
}

type outputWriter struct{ emit func([]byte) }

func (w outputWriter) Write(p []byte) (int, error) {
	w.emit(append([]byte(nil), p...))
	return len(p), nil
}

func (c *Client) Terminal(cols, rows int, emit func([]byte)) (*Terminal, error) {
	if !validSize(cols, rows) {
		return nil, errors.New("无效的终端尺寸")
	}
	timer := time.AfterFunc(20*time.Second, func() { c.Close() })
	defer timer.Stop()
	s, err := c.ssh.NewSession()
	if err != nil {
		return nil, err
	}
	if err = s.RequestPty("xterm-256color", rows, cols, ssh.TerminalModes{ssh.ECHO: 1, ssh.TTY_OP_ISPEED: 14400, ssh.TTY_OP_OSPEED: 14400}); err != nil {
		s.Close()
		return nil, fmt.Errorf("服务器未提供交互终端：%w", err)
	}
	input, err := s.StdinPipe()
	if err != nil {
		s.Close()
		return nil, err
	}
	s.Stdout = outputWriter{emit}
	s.Stderr = outputWriter{emit}
	return &Terminal{session: s, input: input}, nil
}

func validSize(cols, rows int) bool { return cols > 0 && cols <= 2000 && rows > 0 && rows <= 2000 }
func (t *Terminal) Start() error    { return t.session.Shell() }
func (t *Terminal) Wait() error     { return t.session.Wait() }
func (t *Terminal) Write(b []byte) error {
	t.writeMu.Lock()
	defer t.writeMu.Unlock()
	_, err := t.input.Write(b)
	return err
}
func (t *Terminal) Resize(cols, rows int) error {
	if !validSize(cols, rows) {
		return errors.New("无效的终端尺寸")
	}
	return t.session.WindowChange(rows, cols)
}
func (t *Terminal) Close() { t.closeOnce.Do(func() { t.session.Close() }) }

type Files struct{ sftp *sftp.Client }

func (c *Client) Files() (*Files, error) {
	timer := time.AfterFunc(20*time.Second, func() { c.Close() })
	defer timer.Stop()
	// 写入只使用独占临时文件，分片失败时丢弃整个临时文件。
	f, err := sftp.NewClient(c.ssh, sftp.UseConcurrentWrites(true), sftp.MaxConcurrentRequestsPerFile(4))
	if err != nil {
		return nil, fmt.Errorf("服务器未提供 SFTP：%w", err)
	}
	return &Files{sftp: f}, nil
}
func (f *Files) Close() error                            { return f.sftp.Close() }
func (f *Files) Home() (string, error)                   { return f.sftp.RealPath(".") }
func (f *Files) ReadDir(p string) ([]os.FileInfo, error) { return f.sftp.ReadDir(p) }
func (f *Files) Stat(p string) (os.FileInfo, error)      { return f.sftp.Stat(p) }
func (f *Files) Lstat(p string) (os.FileInfo, error)     { return f.sftp.Lstat(p) }
func (f *Files) Open(p string) (io.ReadCloser, error)    { return f.sftp.Open(p) }
func (f *Files) CreateExclusive(p string) (io.WriteCloser, error) {
	return f.sftp.OpenFile(p, os.O_WRONLY|os.O_CREATE|os.O_EXCL)
}
func (f *Files) Rename(from, to string) error { return f.sftp.Rename(from, to) }
func (f *Files) Remove(p string) error        { return f.sftp.Remove(p) }
func (f *Files) Mkdir(p string) error         { return f.sftp.Mkdir(p) }

// 只有网络故障可自动重试。认证与主机身份错误必须由用户处理。
func RetryNetwork(err error) bool {
	var network net.Error
	return errors.As(err, &network) || errors.Is(err, io.EOF) || errors.Is(err, ErrSampleTimeout)
}

func (f *Files) Private(dir string) error { return f.sftp.Chmod(dir, 0700) }
