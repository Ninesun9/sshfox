package transport

import (
	"os/exec"
	"strings"
	"testing"
	"time"
)

func TestDetachedJob(t *testing.T) {
	shell, err := exec.LookPath("sh")
	if err != nil {
		shell = "C:/Program Files/Git/bin/bash.exe"
		if _, e := exec.LookPath(shell); e != nil {
			t.Skip("需要 POSIX shell")
		}
	}
	dir := t.TempDir()
	run := func(script, input string) string {
		c := exec.Command(shell, "-c", "export HOME=$PWD; "+script)
		c.Dir = dir
		c.Stdin = strings.NewReader(input)
		b, e := c.CombinedOutput()
		if e != nil {
			t.Fatalf("%s: %v", b, e)
		}
		return strings.TrimSpace(string(b))
	}
	run("mkdir \"space 'dir\"", "")
	path := run("pwd", "") + "/space 'dir"
	if run(launchScript("abcd1234", path), "sleep 1; echo complete; exit 7\n") != "abcd1234" {
		t.Fatal("未返回编号")
	}
	if !strings.Contains(run(listScript, ""), "running") {
		t.Fatal("未发现正在运行的任务")
	}
	for end := time.Now().Add(5 * time.Second); time.Now().Before(end); {
		if strings.Contains(run(listScript, ""), "failed-7") {
			if run("cat .sshfox/jobs/abcd1234/stdout.log", "") != "complete" {
				t.Fatal("日志错误")
			}
			run(`cd .sshfox/jobs && touch -t 202001010000 abcd1234 && mkdir $(seq 1 91)`, "")
			if strings.Contains(run(listScript, ""), "abcd1234") {
				t.Fatal("旧作业应已超出最近 90 条")
			}
			for _, recent := range []bool{true, false} {
				script, err := jobListScript(recent, []string{"abcd1234"})
				if err != nil {
					t.Fatal(err)
				}
				rows := run(script, "")
				if strings.Count(rows, "abcd1234 failed-7") != 1 || (!recent && strings.Contains(rows, "unknown")) {
					t.Fatal("跟踪旧作业失败", rows)
				}
			}
			return
		}
		time.Sleep(200 * time.Millisecond)
	}
	t.Fatal("未取回退出码")
}
