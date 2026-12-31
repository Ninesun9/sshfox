//go:build windows && desktoptest && livecheck

package main

import (
	"context"
	"encoding/json"
	"github.com/wailsapp/wails/v2"
	"github.com/wailsapp/wails/v2/pkg/runtime"
	"golang.org/x/sys/windows"
	"os"
	"path/filepath"
	"regexp"
	goruntime "runtime"
	"sshfoxwin/internal/domain"
	"strings"
	"testing"
	"time"
)

func TestControllerDesktop(t *testing.T) {
	phase := os.Getenv("SSHFOX_CONTROL_PHASE")
	if phase != "submit" && phase != "read" {
		t.Skip()
	}
	goruntime.LockOSThread()
	defer goruntime.UnlockOSThread()
	if err := windows.CoInitializeEx(0, windows.COINIT_APARTMENTTHREADED); err != nil {
		t.Fatal(err)
	}
	defer windows.CoUninitialize()
	a := NewApp(filepath.Join(os.Getenv("LOCALAPPDATA"), "SSHFox", "hosts.json"))
	path := "build/controller-trial.json"
	hosts := a.GetState().Hosts
	project := os.Getenv("SSHFOX_PROJECT")
	checkFleetIDs(t, hosts)
	if !regexp.MustCompile("^[0-9a-f]{32}$").MatchString(project) {
		t.Fatal("配置变化")
	}
	for _, i := range []int{0, 1, 4, 5} {
		if a.store.Authorize(project, hosts[i].ID, true) != nil {
			t.Fatal("授权变化")
		}
	}
	j := trial{project, hosts[1].ID, "", domain.NewID()}
	if phase == "read" {
		data, e := os.ReadFile(path)
		if e != nil || json.Unmarshal(data, &j) != nil || j.Host != hosts[1].ID || j.Project != project {
			t.Fatal("清单异常")
		}
	} else if _, e := os.Stat(path); !os.IsNotExist(e) {
		t.Fatal("请先回读上一任务")
	}
	opts := desktopOptions(a)
	opts.StartHidden = true
	done := make(chan string, 1)
	opts.OnDomReady = func(ctx context.Context) {
		go func() {
			finish := func(msg string) {
				select {
				case done <- msg:
					runtime.Quit(ctx)
				default:
				}
			}
			timer := time.AfterFunc(80*time.Second, func() { finish("超时") })
			defer timer.Stop()
			for !a.NodeStates()[j.Host].Online {
				if ctx.Err() != nil {
					return
				}
				time.Sleep(300 * time.Millisecond)
			}
			if phase == "submit" {
				cmd := "/usr/local/bin/sshfox-controller " + project + " " + j.Token + " trial && echo END-" + j.Token
				id, e := a.SubmitJob(project, j.Host, "/tmp", cmd)
				if e != nil {
					finish(e.Error())
					return
				}
				j.ID = id
				data, _ := json.Marshal(j)
				if os.WriteFile(path, data, 0600) != nil {
					finish("清单写入失败")
					return
				}
				t.Log("提交", id, j.Token, time.Now().UTC())
				finish("OK")
				return
			}
			status, e := a.RemoteJobs(project, j.Host)
			if e != nil {
				finish(e.Error())
				return
			}
			out, e := a.JobOutput(project, j.Host, j.ID)
			if e != nil {
				finish(e.Error())
				return
			}
			t.Log(j.ID, status[j.ID], out)
			if status[j.ID] != "done" || !strings.Contains(out, "退出码75") || !strings.Contains(out, "核验通过") || !strings.Contains(out, "AI 汇报") || strings.Count(out, "END-"+j.Token) != 1 {
				finish("未通过")
				return
			}
			showTrialResults(ctx, []trial{j}, finish)
		}()
	}
	if e := wails.Run(opts); e != nil {
		t.Fatal(e)
	}
	select {
	case msg := <-done:
		if msg != "OK" {
			t.Fatal(msg)
		}
	default:
		t.Fatal("提前退出")
	}
	t.Log(phase, "完成", time.Now().UTC())
}
