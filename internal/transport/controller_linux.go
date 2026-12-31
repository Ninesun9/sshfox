package transport

import (
	"crypto/ed25519"
	"crypto/rand"
	"errors"
	"golang.org/x/crypto/ssh"
	"net"
	"os"
	"strings"
	"time"
)

type Worker struct {
	ID      string
	Local   bool
	Address string
	Keys    map[string]string
}
type Lease struct{ key ssh.Signer }

func PersistentLease(path string) (*Lease, error) {
	b, e := os.ReadFile(path)
	if os.IsNotExist(e) {
		_, key, err := ed25519.GenerateKey(rand.Reader)
		if err != nil {
			return nil, err
		}
		b = key.Seed()
		if e = os.WriteFile(path+".new", b, 0600); e != nil {
			return nil, e
		}
		if e = os.Rename(path+".new", path); e != nil {
			return nil, e
		}
	} else if e != nil {
		return nil, e
	}
	if len(b) != ed25519.SeedSize {
		return nil, errors.New("节点凭据损坏")
	}
	signer, e := ssh.NewSignerFromKey(ed25519.NewKeyFromSeed(b))
	clear(b)
	return &Lease{signer}, e
}
func (l *Lease) Public() []byte { return ssh.MarshalAuthorizedKey(l.key.PublicKey()) }
func (l *Lease) Request(w Worker, operation string) (string, int) {
	switch operation {
	case "sample", "sum", "even":
	default:
		return "", 126
	}
	c, e := net.DialTimeout("tcp", w.Address, 6*time.Second)
	if e != nil {
		return "", 255
	}
	defer c.Close()
	c.SetDeadline(time.Now().Add(14 * time.Second))
	cfg := &ssh.ClientConfig{User: "sshfoxprobe", Auth: []ssh.AuthMethod{ssh.PublicKeys(l.key)}, HostKeyCallback: func(_ string, _ net.Addr, k ssh.PublicKey) error {
		if w.Keys[k.Type()] != ssh.FingerprintSHA256(k) {
			return errors.New("主机指纹不一致")
		}
		return nil
	}}
	for _, alg := range []string{ssh.KeyAlgoED25519, ssh.KeyAlgoECDSA256, ssh.KeyAlgoECDSA384, ssh.KeyAlgoECDSA521} {
		if w.Keys[alg] != "" {
			cfg.HostKeyAlgorithms = append(cfg.HostKeyAlgorithms, alg)
		}
	}
	if w.Keys[ssh.KeyAlgoRSA] != "" {
		cfg.HostKeyAlgorithms = append(cfg.HostKeyAlgorithms, ssh.KeyAlgoRSASHA512, ssh.KeyAlgoRSASHA256)
	}
	conn, ch, r, e := ssh.NewClientConn(c, w.Address, cfg)
	if e != nil {
		return "", 255
	}
	client := ssh.NewClient(conn, ch, r)
	defer client.Close()
	s, e := client.NewSession()
	if e != nil {
		return "", 255
	}
	defer s.Close()
	var b limitedOutput
	s.Stdout = &b
	e = s.Run(operation)
	code := 0
	if e != nil {
		code = 255
		var ex *ssh.ExitError
		if errors.As(e, &ex) {
			code = ex.ExitStatus()
		}
	}
	return strings.TrimSpace(b.buf.String()), code
}
