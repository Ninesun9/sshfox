// Package testserver 为集成测试提供只监听本机、使用临时密钥的真实 SSH/SFTP 服务。
package testserver

import (
	"crypto/ed25519"
	"crypto/rand"
	"errors"
	"io"
	"net"
	"regexp"
	"strconv"
	"strings"
	"sync"
	"testing"

	"github.com/pkg/sftp"
	"golang.org/x/crypto/ssh"
	"sshfoxwin/internal/domain"
)

type Server struct {
	homePort        int
	homeLink        *ssh.ServerConn
	fixtureID       string
	Host            domain.Host
	Fingerprint     string
	mu              sync.Mutex
	connections     map[net.Conn]bool
	listener        net.Listener
	closing         bool
	wg              sync.WaitGroup
	AuthCount       int
	AuthorizedKey   []byte
	fileConnections map[net.Conn]bool
	rejectShell     bool
	stallFiles      bool
	FileRequests    chan struct{}
}

func Start(t testing.TB) *Server {
	t.Helper()
	_, key, err := ed25519.GenerateKey(rand.Reader)
	if err != nil {
		t.Fatal(err)
	}
	signer, err := ssh.NewSignerFromKey(key)
	if err != nil {
		t.Fatal(err)
	}
	s := &Server{connections: map[net.Conn]bool{}, fileConnections: map[net.Conn]bool{}, FileRequests: make(chan struct{}, 16), Fingerprint: ssh.FingerprintSHA256(signer.PublicKey())}
	config := &ssh.ServerConfig{PasswordCallback: func(c ssh.ConnMetadata, password []byte) (*ssh.Permissions, error) {
		s.mu.Lock()
		s.AuthCount++
		s.mu.Unlock()
		if c.User() == "tester" && string(password) == "test-password" {
			return nil, nil
		}
		return nil, errors.New("认证失败")
	}}
	config.PublicKeyCallback = func(c ssh.ConnMetadata, key ssh.PublicKey) (*ssh.Permissions, error) {
		s.mu.Lock()
		defer s.mu.Unlock()
		if c.User() == "tester" && string(key.Marshal()) == string(s.AuthorizedKey) {
			return nil, nil
		}
		return nil, errors.New("未授权公钥")
	}
	config.AddHostKey(signer)
	s.listener, err = net.Listen("tcp", "127.0.0.1:0")
	if err != nil {
		t.Fatal(err)
	}
	address, port, _ := net.SplitHostPort(s.listener.Addr().String())
	p, _ := strconv.Atoi(port)
	s.Host = domain.Host{ID: domain.NewID(), Name: "本机协议测试", Address: address, Port: p, Username: "tester", AuthKind: "password"}
	handlers := sftp.InMemHandler()
	handlers.FileCmd = memoryPermissions{handlers.FileCmd}
	s.wg.Add(1)
	go func() {
		defer s.wg.Done()
		for {
			conn, err := s.listener.Accept()
			if err != nil {
				return
			}
			s.mu.Lock()
			if s.closing {
				s.mu.Unlock()
				conn.Close()
				return
			}
			s.connections[conn] = true
			s.wg.Add(1)
			s.mu.Unlock()
			go func() {
				defer s.wg.Done()
				defer conn.Close()
				defer func() { s.mu.Lock(); delete(s.connections, conn); delete(s.fileConnections, conn); s.mu.Unlock() }()
				server, channels, requests, err := ssh.NewServerConn(conn, config)
				if err != nil {
					return
				}
				defer server.Close()
				go func() {
					for r := range requests {
						var bind struct {
							Host string
							Port uint32
						}
						ok := false
						s.mu.Lock()
						if ssh.Unmarshal(r.Payload, &bind) == nil && bind.Host == "127.0.0.1" && s.homePort != 0 && int(bind.Port) == s.homePort {
							if r.Type == "tcpip-forward" && s.homeLink == nil {
								s.homeLink = server
								ok = true
							}
							if r.Type == "cancel-tcpip-forward" && s.homeLink == server {
								s.homeLink = nil
								ok = true
							}
						}
						s.mu.Unlock()
						r.Reply(ok, nil)
					}
				}()
				for incoming := range channels {
					if incoming.ChannelType() == "direct-tcpip" {
						s.mu.Lock()
						port, link := s.homePort, s.homeLink
						s.mu.Unlock()
						var d struct {
							Host   string
							Port   uint32
							Origin string
							From   uint32
						}
						if link == nil || port == 0 || ssh.Unmarshal(incoming.ExtraData(), &d) != nil || d.Host != "127.0.0.1" || int(d.Port) != port {
							incoming.Reject(ssh.Prohibited, "仅允许指定本机测试服务")
							continue
						}
						target, reqs, e := link.OpenChannel("forwarded-tcpip", ssh.Marshal(struct {
							Host   string
							Port   uint32
							Origin string
							From   uint32
						}{"127.0.0.1", uint32(port), "127.0.0.1", 12345}))
						if e == nil {
							go ssh.DiscardRequests(reqs)
						}
						if e != nil {
							incoming.Reject(ssh.ConnectionFailed, "目标失联")
							continue
						}
						ch, req, e := incoming.Accept()
						if e != nil {
							target.Close()
							continue
						}
						go ssh.DiscardRequests(req)
						go func() { defer target.Close(); io.Copy(target, ch) }()
						go func() { defer ch.Close(); io.Copy(ch, target) }()
						continue
					}
					if incoming.ChannelType() != "session" {
						incoming.Reject(ssh.UnknownChannelType, "只接受会话")
						continue
					}
					channel, requests, err := incoming.Accept()
					if err != nil {
						continue
					}
					go func() {
						defer channel.Close()
						for req := range requests {
							switch req.Type {
							case "pty-req", "window-change":
								req.Reply(true, nil)
							case "exec":
								req.Reply(true, nil)
								var request struct{ Command string }
								if ssh.Unmarshal(req.Payload, &request) != nil {
									return
								}
								cmd := request.Command
								// 仅返回固定测试结果，不执行客户端发来的脚本。
								switch {
								case strings.Contains(cmd, "cat > \"$d/command.sh\""):
									input, _ := io.ReadAll(io.LimitReader(channel, 128))
									if string(input) != "echo fixture\n" {
										return
									}
									id := regexp.MustCompile("[0-9a-f]{32}").FindString(cmd)
									s.mu.Lock()
									s.fixtureID = id
									s.mu.Unlock()
									io.WriteString(channel, id+"\n")
								case strings.Contains(cmd, "while IFS= read -r id"):
									s.mu.Lock()
									id := s.fixtureID
									s.mu.Unlock()
									if id != "" {
										io.WriteString(channel, id+" done\n")
									}
								case strings.HasPrefix(cmd, "tail -c 8000"):
									io.WriteString(channel, "fixture\n")
								default:
									channel.Write([]byte("1.25\n8\n4194304\n10485760\ncpu 1200 300\nnet 2500 1200\ngpu 0 65 4096 8192\n"))
								}

								channel.SendRequest("exit-status", false, ssh.Marshal(struct{ Status uint32 }{0}))
								return
							case "shell":
								s.mu.Lock()
								reject := s.rejectShell
								s.rejectShell = false
								s.mu.Unlock()
								if reject {
									req.Reply(false, nil)
									return
								}
								req.Reply(true, nil)
								channel.Write([]byte("SSHFox 测试终端 ready\r\n"))
								io.Copy(channel, channel)
								return
							case "subsystem":
								var sub struct{ Name string }
								if ssh.Unmarshal(req.Payload, &sub) != nil || sub.Name != "sftp" {
									req.Reply(false, nil)
									continue
								}
								select {
								case s.FileRequests <- struct{}{}:
								default:
								}
								s.mu.Lock()
								stall := s.stallFiles
								s.stallFiles = false
								s.mu.Unlock()
								if stall {
									io.Copy(io.Discard, channel)
									return
								}
								req.Reply(true, nil)
								s.mu.Lock()
								s.fileConnections[conn] = true
								s.mu.Unlock()
								sftp.NewRequestServer(channel, handlers).Serve()
								return
							default:
								req.Reply(false, nil)
							}
						}
					}()
				}
			}()
		}
	}()
	t.Cleanup(s.Close)
	return s
}

func (s *Server) AuthenticationAttempts() int { s.mu.Lock(); defer s.mu.Unlock(); return s.AuthCount }
func (s *Server) RejectNextShell()            { s.mu.Lock(); defer s.mu.Unlock(); s.rejectShell = true }
func (s *Server) StallNextFiles()             { s.mu.Lock(); defer s.mu.Unlock(); s.stallFiles = true }
func (s *Server) DisconnectFiles() {
	s.mu.Lock()
	defer s.mu.Unlock()
	for conn := range s.fileConnections {
		conn.Close()
	}
}
func (s *Server) AuthorizeKey(key ssh.PublicKey) {
	s.mu.Lock()
	defer s.mu.Unlock()
	s.AuthorizedKey = append([]byte(nil), key.Marshal()...)
}
func (s *Server) Close() {
	s.mu.Lock()
	if s.closing {
		s.mu.Unlock()
		return
	}
	s.closing = true
	s.listener.Close()
	for c := range s.connections {
		c.Close()
	}
	s.mu.Unlock()
	s.wg.Wait()
}

// 只允许转到另一个回环测试服务的临时端口。
func (s *Server) LinkFixture(t testing.TB, home *Server) {
	t.Helper()
	s.mu.Lock()
	s.homePort = home.Host.Port
	s.mu.Unlock()
	cl, e := ssh.Dial("tcp", s.listener.Addr().String(), &ssh.ClientConfig{User: "tester", Auth: []ssh.AuthMethod{ssh.Password("test-password")}, HostKeyCallback: func(_ string, _ net.Addr, k ssh.PublicKey) error {
		if ssh.FingerprintSHA256(k) != s.Fingerprint {
			return errors.New("测试中继身份不符")
		}
		return nil
	}})
	if e != nil {
		t.Fatal(e)
	}
	t.Cleanup(func() { cl.Close() })
	l, e := cl.Listen("tcp", home.listener.Addr().String())
	if e != nil {
		t.Fatal(e)
	}
	t.Cleanup(func() { l.Close() })
	go func() {
		for {
			incoming, e := l.Accept()
			if e != nil {
				return
			}
			local, e := net.Dial("tcp", home.listener.Addr().String())
			if e != nil {
				incoming.Close()
				continue
			}
			go func() { defer local.Close(); io.Copy(local, incoming) }()
			go func() { defer incoming.Close(); io.Copy(incoming, local) }()
		}
	}()
}

// 内存文件系统无权限位，原处理器在目录 Setstat 时会误用文件写操作。
type memoryPermissions struct{ sftp.FileCmder }

func (m memoryPermissions) Filecmd(r *sftp.Request) error {
	if r.Method == "Setstat" && r.AttrFlags().Permissions && !r.AttrFlags().Size {
		return nil
	}
	return m.FileCmder.Filecmd(r)
}
