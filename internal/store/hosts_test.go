package store

import (
	"os"
	"path/filepath"
	"strings"
	"testing"

	"sshfoxwin/internal/domain"
)

func exampleHost() domain.Host {
	return domain.Host{Name: "开发机", Address: "example.test", Port: 22, Username: "dev", AuthKind: "password"}
}

func TestTrustPersistenceAndAddressChange(t *testing.T) {
	file := filepath.Join(t.TempDir(), "hosts.json")
	s := Open(file)
	h, err := s.Save(exampleHost())
	if err != nil {
		t.Fatal(err)
	}
	if err = s.Trust(h, "ssh-ed25519", "SHA256:test"); err != nil {
		t.Fatal(err)
	}
	h, err = Open(file).Host(h.ID)
	if err != nil || h.TrustedKeys["ssh-ed25519"] != "SHA256:test" {
		t.Fatalf("指纹未恢复：%+v %v", h, err)
	}
	h.Name = "已改名"
	h, err = s.Save(h)
	if err != nil || h.TrustedKeys["ssh-ed25519"] != "SHA256:test" {
		t.Fatal("改名丢失指纹", err)
	}
	h.Address = "other.test"
	h, err = s.Save(h)
	if err != nil || len(h.TrustedKeys) != 0 {
		t.Fatal("换地址保留了旧指纹", err)
	}
}
func TestKnownKeyCannotBeOverwritten(t *testing.T) {
	s := Open(filepath.Join(t.TempDir(), "hosts.json"))
	h, _ := s.Save(exampleHost())
	if err := s.Trust(h, "ssh-ed25519", "SHA256:first"); err != nil {
		t.Fatal(err)
	}
	if err := s.Trust(h, "ssh-ed25519", "SHA256:other"); err == nil {
		t.Fatal("静默覆盖了主机密钥")
	}
	h.Address = "changed.test"
	if err := s.Trust(h, "ecdsa-sha2-nistp256", "SHA256:second"); err == nil {
		t.Fatal("信任了过期主机配置")
	}
}
func TestCorruptAndFutureConfigCannotBeOverwritten(t *testing.T) {
	for _, data := range []string{"{broken", `{"version":2,"hosts":[]}`, `{"version":1,"hosts":null}`, `{"version":1,"hosts":[{"id":"x"}]}`} {
		t.Run(data, func(t *testing.T) {
			file := filepath.Join(t.TempDir(), "hosts.json")
			os.WriteFile(file, []byte(data), 0600)
			s := Open(file)
			if s.Warning() == "" {
				t.Fatal("未提示配置损坏")
			}
			if _, err := s.Save(exampleHost()); err == nil {
				t.Fatal("配置损坏后仍可写入")
			}
			if err := s.Delete("x"); err == nil {
				t.Fatal("损坏配置被删除操作覆盖")
			}
			b, _ := os.ReadFile(file)
			if string(b) != data {
				t.Fatal("原文件已丢失")
			}
		})
	}
}
func TestReturnedHostsCannotMutateStore(t *testing.T) {
	s := Open(filepath.Join(t.TempDir(), "hosts.json"))
	h, _ := s.Save(exampleHost())
	s.Trust(h, "test", "SHA256:trusted")
	got, _ := s.Host(h.ID)
	got.TrustedKeys["test"] = "modified"
	again, _ := s.Host(h.ID)
	if again.TrustedKeys["test"] != "SHA256:trusted" {
		t.Fatal("外部改动泄漏到存储")
	}
}
func TestUIInputCannotSetTrustedKeys(t *testing.T) {
	s := Open(filepath.Join(t.TempDir(), "hosts.json"))
	h := exampleHost()
	h.TrustedKeys = map[string]string{"ssh-ed25519": "unverified"}
	saved, err := s.Save(h)
	if err != nil || len(saved.TrustedKeys) != 0 {
		t.Fatal("界面绕过了指纹确认", err)
	}
	b, _ := os.ReadFile(s.file)
	if strings.Contains(string(b), "unverified") {
		t.Fatal("保存了未经确认的指纹")
	}
}
func TestFailedSaveDoesNotPublishMemoryState(t *testing.T) {
	root := t.TempDir()
	file := filepath.Join(root, "blocked", "hosts.json")
	os.WriteFile(filepath.Join(root, "blocked"), []byte("file"), 0600)
	s := Open(file)
	if _, err := s.Save(exampleHost()); err == nil {
		t.Fatal("预期写入失败")
	}
	if len(s.Hosts()) != 0 {
		t.Fatal("写入失败仍发布了数据")
	}
}
