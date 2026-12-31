package main

import (
	"os"
	"path/filepath"
	"strings"
	"testing"
)

func TestRequestOnce(t *testing.T) {
	dir := filepath.Join(t.TempDir(), "job")
	if e := prepare(dir, t.TempDir(), strings.NewReader("echo first")); e != nil {
		t.Fatal(e)
	}
	if e := prepare(dir, t.TempDir(), strings.NewReader("echo second")); e == nil {
		t.Fatal("重复请求覆盖")
	}
	b, e := os.ReadFile(filepath.Join(dir, "command.sh"))
	if e != nil || string(b) != "echo first" {
		t.Fatal("命令改变")
	}
	if e = run([]string{"submit", "../other", "abc"}); e == nil {
		t.Fatal("目录越界")
	}
	if e = run([]string{"agent", "valid", "../job"}); e == nil {
		t.Fatal("编号越界")
	}
}
func TestAgentExit(t *testing.T) {
	if _, e := os.Stat("/bin/sh"); e != nil {
		t.Skip("需要 /bin/sh")
	}
	dir := filepath.Join(t.TempDir(), "job")
	if e := prepare(dir, t.TempDir(), strings.NewReader("echo hello; exit 7")); e != nil {
		t.Fatal(e)
	}
	if e := execute(dir); e != nil {
		t.Fatal(e)
	}
	if e := execute(dir); e == nil {
		t.Fatal("重复执行")
	}
	for name, want := range map[string]string{"exit-code": "7\n", "stdout.log": "hello\n"} {
		b, e := os.ReadFile(filepath.Join(dir, name))
		if e != nil || string(b) != want {
			t.Fatal(name, e)
		}
	}
}
