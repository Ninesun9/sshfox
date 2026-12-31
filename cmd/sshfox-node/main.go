// SSHFox 节点端。Controller 通过 SSH 接收一次请求，Agent 由 systemd 独立托管。
package main

import (
	"bytes"
	"errors"
	"fmt"
	"io"
	"os"
	"os/exec"
	"path/filepath"
	"regexp"
	"strconv"
	"strings"
	"time"
)

var key = regexp.MustCompile("^[a-zA-Z0-9-]{1,64}$")

func main() {
	if err := run(os.Args[1:]); err != nil {
		fmt.Fprintln(os.Stderr, err)
		os.Exit(1)
	}
}

func run(args []string) error {
	if len(args) != 3 || !key.MatchString(args[2]) || (args[1] != "" && !key.MatchString(args[1])) {
		return errors.New("节点请求无效")
	}
	home, err := os.UserHomeDir()
	if err != nil {
		return err
	}
	base := filepath.Join(home, ".sshfox")
	if args[1] != "" {
		base = filepath.Join(base, "projects", args[1])
	}
	dir := filepath.Join(base, "jobs", args[2])
	switch args[0] {
	case "submit":
		cwd, err := os.Getwd()
		if err != nil {
			return err
		}
		exe, err := os.Executable()
		if err != nil {
			return err
		}
		if err = prepare(dir, cwd, os.Stdin); err != nil {
			return err
		}
		// 仅传编号，不将任务正文写入进程参数。
		cmd := exec.Command("systemd-run", "--quiet", "--unit=sshfox-"+args[2], "--setenv=HOME="+home, exe, "agent", args[1], args[2])
		if err = cmd.Run(); err != nil {
			return err
		}
		fmt.Println(args[2])
		return nil
	case "agent":
		return execute(dir)
	}
	return errors.New("未知节点操作")
}

func prepare(dir, cwd string, r io.Reader) error {
	body, err := io.ReadAll(io.LimitReader(r, 65538))
	if err != nil || len(body) > 65537 || len(bytes.TrimSpace(body)) == 0 || bytes.IndexByte(body, 0) >= 0 || !filepath.IsAbs(cwd) {
		return errors.New("作业参数无效")
	}
	if err = os.MkdirAll(filepath.Dir(dir), 0700); err != nil {
		return err
	}
	if err = os.Mkdir(dir, 0700); err != nil {
		return err
	}
	if err = os.WriteFile(filepath.Join(dir, "cwd"), []byte(cwd), 0600); err != nil {
		return err
	}
	return os.WriteFile(filepath.Join(dir, "command.sh"), body, 0600)
}

func execute(dir string) error {
	// 排他创建日志作为一次性执行标识，意外中止后也不自动重复副作用。
	cwd, err := os.ReadFile(filepath.Join(dir, "cwd"))
	if err != nil {
		return err
	}
	log, err := os.OpenFile(filepath.Join(dir, "stdout.log"), os.O_CREATE|os.O_EXCL|os.O_WRONLY, 0600)
	if err != nil {
		return err
	}
	defer log.Close()
	write := func(name, value string) error {
		p := filepath.Join(dir, name)
		if e := os.WriteFile(p+".tmp", []byte(value+"\n"), 0600); e != nil {
			return e
		}
		return os.Rename(p+".tmp", p)
	}
	if err = write("pid", strconv.Itoa(os.Getpid())); err != nil {
		return err
	}
	if err = write("started", time.Now().UTC().Format(time.RFC3339Nano)); err != nil {
		return err
	}
	cmd := exec.Command("/bin/sh", filepath.Join(dir, "command.sh"))
	cmd.Dir = string(cwd)
	cmd.Stdout = log
	cmd.Stderr = log
	code := 0
	if err = cmd.Run(); err != nil {
		code = 127
		var exit *exec.ExitError
		if errors.As(err, &exit) {
			code = exit.ExitCode()
			if code < 0 {
				code = 128
			}
		} else {
			fmt.Fprintln(log, "启动失败", strings.TrimSpace(err.Error()))
		}
	}
	if err = log.Sync(); err != nil {
		return err
	}
	if err = write("finished", time.Now().UTC().Format(time.RFC3339Nano)); err != nil {
		return err
	}
	return write("exit-code", strconv.Itoa(code))
}
