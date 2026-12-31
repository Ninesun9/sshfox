package testserver

import (
	"crypto/ed25519"
	"crypto/rand"
	"encoding/pem"
	"golang.org/x/crypto/ssh"
	"os"
	"path/filepath"
	"testing"
)

func (s *Server) EncryptedKey(t testing.TB) string {
	t.Helper()
	_, key, e := ed25519.GenerateKey(rand.Reader)
	if e != nil {
		t.Fatal(e)
	}
	signer, e := ssh.NewSignerFromKey(key)
	if e != nil {
		t.Fatal(e)
	}
	s.AuthorizeKey(signer.PublicKey())
	block, e := ssh.MarshalPrivateKeyWithPassphrase(key, "fixture", []byte("fixture-passphrase"))
	if e != nil {
		t.Fatal(e)
	}
	p := filepath.Join(t.TempDir(), "test-key")
	if e = os.WriteFile(p, pem.EncodeToMemory(block), 0600); e != nil {
		t.Fatal(e)
	}
	return p
}
