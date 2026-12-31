//go:build windows && desktoptest && livecheck

package main

import (
	"context"
	"encoding/json"
	"fmt"
	"github.com/wailsapp/wails/v2"
	"github.com/wailsapp/wails/v2/pkg/runtime"
	"golang.org/x/sys/windows"
	"os"
	"path/filepath"
	goruntime "runtime"
	"sshfoxwin/internal/domain"
	"strings"
	"sync"
	"testing"
	"time"
)

// 独立进程分别提交和回读。验收清单只含项目、节点、作业编号及随机标识。
type trial struct{ Project, Host, ID, Token string }

func TestAgentDesktop(t *testing.T) {
	phase := os.Getenv("SSHFOX_DESKTOP_PHASE")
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
	path := "build/agent-trials.json"
	var jobs []trial
	if phase == "read" {
		data, e := os.ReadFile(path)
		if e != nil || json.Unmarshal(data, &jobs) != nil || len(jobs) != 6 {
			t.Fatal("验收清单不完整")
		}
	} else {
		if _, e := os.Stat(path); !os.IsNotExist(e) {
			t.Fatal("已有验收清单，请先回读")
		}
		for _, h := range a.GetState().Hosts {
			for _, p := range a.Projects() {
				if a.store.Authorize(p.ID, h.ID, true) == nil {
					jobs = append(jobs, trial{p.ID, h.ID, "", domain.NewID()})
					break
				}
			}
		}
		if len(jobs) != 6 {
			t.Fatal("需六台已获执行授权的主机")
		}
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
			timer := time.AfterFunc(140*time.Second, func() { finish("超时") })
			defer timer.Stop()
			for {
				states := a.NodeStates()
				ready := true
				for _, j := range jobs {
					if !states[j.Host].Online {
						ready = false
					}
				}
				if ready {
					break
				}
				if ctx.Err() != nil {
					return
				}
				time.Sleep(time.Second)
			}
			if phase == "submit" {
				var wg sync.WaitGroup
				for i := range jobs {
					wg.Add(1)
					go func() {
						defer wg.Done()
						j := &jobs[i]
						id, e := a.SubmitJob(j.Project, j.Host, "/tmp", "set -eu; echo START-"+j.Token+"; date -u +%s; sleep 45; echo END-"+j.Token+"; date -u +%s")
						if e != nil {
							t.Error(e)
							return
						}
						j.ID = id
						t.Log("提交", i, id, time.Now().UTC())
					}()
				}
				wg.Wait()
				data, _ := json.Marshal(jobs)
				if err := os.WriteFile(path, data, 0600); err != nil {
					finish(err.Error())
					return
				}
				for _, j := range jobs {
					if j.ID == "" {
						finish("提交失败")
						return
					}
				}
				for i := range jobs {
					wg.Add(1)
					go func() {
						defer wg.Done()
						j := jobs[i]
						out, e := a.JobOutput(j.Project, j.Host, j.ID)
						if e != nil || !strings.HasPrefix(out, "START-"+j.Token) || strings.Contains(out, "END-") {
							t.Errorf("启动检查失败 %d %v", i, e)
						}
					}()
				}
				wg.Wait()
				finish("OK")
				return
			}
			for i, j := range jobs {
				status, e := a.RemoteJobs(j.Project, j.Host)
				if e != nil || status[j.ID] != "done" {
					finish(fmt.Sprintf("任务 %d 状态 %s %v", i, status[j.ID], e))
					return
				}
				out, e := a.JobOutput(j.Project, j.Host, j.ID)
				if e != nil || strings.Count(out, "START-"+j.Token) != 1 || strings.Count(out, "END-"+j.Token) != 1 {
					finish("输出不匹配")
					return
				}
				nodeCtx, client, e := a.jobNode(j.Project, j.Host, true)
				if e != nil {
					finish(e.Error())
					return
				}
				stamps, e := client.AgentTimes(nodeCtx, j.Project, j.ID)
				fields := strings.Fields(stamps)
				if e != nil || len(fields) != 2 {
					finish("缺少 Agent 时间")
					return
				}
				start, e1 := time.Parse(time.RFC3339Nano, fields[0])
				end, e2 := time.Parse(time.RFC3339Nano, fields[1])
				if e1 != nil || e2 != nil || end.Sub(start) < 45*time.Second {
					finish("Agent 时间异常")
					return
				}
				t.Log("回读", i, j.ID, fields)
			}
			showTrialResults(ctx, jobs, finish)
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

func showTrialResults(ctx context.Context, jobs []trial, finish func(string)) {
	data, _ := json.Marshal(jobs)
	result := make(chan string, 1)
	runtime.EventsOnce(ctx, "trial-result", func(v ...interface{}) { result <- fmt.Sprint(v[0]) })
	runtime.WindowExecJS(ctx, `(async()=>{
 const jobs=`+string(data)+`, $=id=>document.getElementById(id),picker=$('project'),prev=picker.value;
 const wait=async fn=>{for(let n=0;n<150;n++){const v=fn();if(v)return v;await new Promise(r=>setTimeout(r,100))}throw Error('等待超时')};
 const pick=id=>{picker.value=id;picker.dispatchEvent(new Event('change'))};
 let msg='OK';
 try{
 for(const j of jobs){
 if(picker.value!==j.Project)pick(j.Project);
 $('sync-jobs').click();
 const row=await wait(()=>[...document.querySelectorAll('.job-row.done')].find(x=>x.title.endsWith(j.ID)));
 row.click();await wait(()=>$('output').textContent.includes('END-'+j.Token));
 $('job-log').close();
 }
 }catch(e){msg=String(e)}finally{pick(prev);window.runtime.EventsEmit('trial-result',msg)}
 })()`)
	select {
	case msg := <-result:
		finish(msg)
	case <-ctx.Done():
	}
}
