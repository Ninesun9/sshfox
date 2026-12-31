//go:build windows && desktoptest && livecheck

package main

import (
	"context"
	"fmt"
	"github.com/wailsapp/wails/v2"
	"github.com/wailsapp/wails/v2/pkg/runtime"
	"golang.org/x/sys/windows"
	"os"
	"path/filepath"
	goruntime "runtime"
	"strings"
	"testing"
	"time"
)

func TestFleetChat(t *testing.T) {
	mode := os.Getenv("SSHFOX_CHAT")
	if mode != "send" && mode != "read" {
		t.Skip()
	}
	project := os.Getenv("SSHFOX_PROJECT")
	if !fleetID.MatchString(project) {
		t.Fatal("需指定测试项目")
	}
	geo := os.Getenv("SSHFOX_REPORT") == "gitlab"
	path := "build/chat-" + project + ".id"
	if geo {
		path = "build/geo-" + project + ".id"
	}
	b, e := os.ReadFile(path)
	if mode == "send" && !os.IsNotExist(e) {
		t.Fatal("重复提交")
	}
	if mode == "read" && !fleetID.Match(b) {
		t.Fatal("无任务编号")
	}
	goruntime.LockOSThread()
	defer goruntime.UnlockOSThread()
	if err := windows.CoInitializeEx(0, windows.COINIT_APARTMENTTHREADED); err != nil {
		t.Fatal(err)
	}
	defer windows.CoUninitialize()
	a := NewApp(filepath.Join(os.Getenv("LOCALAPPDATA"), "SSHFox", "hosts.json"))
	opts := desktopOptions(a)
	opts.StartHidden = true
	done := make(chan string, 1)
	opts.OnDomReady = func(ctx context.Context) {
		finish := func(msg string) {
			select {
			case done <- msg:
				runtime.Quit(ctx)
			default:
			}
		}
		runtime.EventsOnce(ctx, "chat-proof", func(v ...interface{}) { finish(fmt.Sprint(v[0])) })
		time.AfterFunc(85*time.Second, func() { finish("等待超时") })
		runtime.WindowExecJS(ctx, `(async()=>{
 const geo=`+fmt.Sprint(geo)+`;const $=id=>document.getElementById(id), project='`+project+`',key='`+string(b)+`';
 const wait=async(f,name)=>{for(let i=0;i<240;i++){const x=f();if(x)return x;await new Promise(r=>setTimeout(r,125))}throw Error(name+' '+$('fleet-status')?.textContent+' '+$('toast')?.textContent)};
 const report=x=>window.runtime.EventsEmit('chat-proof',x);
 try{
 await wait(()=>Array.from($('project')?.options||[]).some(o=>o.value===project),'项目');
 const pick=$('project');pick.value=project;pick.dispatchEvent(new Event('change'));
 if(!$('fleet-mode').checked)$('fleet-mode').click();
 await wait(()=>$('fleet-status').textContent.includes('在线'),'心跳');
 if(!key){
 const before=new Set([...$('fleet-list').children].map(x=>x.dataset.request));
 $('command').value='请在获准执行的节点中选择空闲机器，实际计算1至10000的整数和与偶数和，独立校验并汇报。';
 if(geo){
 $('command').value='';$('fleet-example').click();
 $('fleet-frequency').value='once';$('fleet-frequency').dispatchEvent(new Event('change'));
 const d=new Date(Date.now()+85000);$('fleet-at').value=new Date(d.getTime()-d.getTimezoneOffset()*60000).toISOString().slice(0,16);
 }
 $('submit-job').click();
 await wait(()=>$('confirm-dialog').open,'确认');
 if(!$('confirm-title').textContent.includes('常驻总管'))throw Error('非总管');
 if(geo&&(!$('confirm-text').textContent.includes('定时一次')||!$('confirm-text').textContent.includes('GitLab')))throw Error('未确认定时周报');
 $('confirm-yes').click();
 const row=await wait(()=>[...$('fleet-list').children].find(x=>!before.has(x.dataset.request)),'任务');
 report(row.dataset.request);
 }else{
 const row=await wait(()=>[...$('fleet-list').children].find(x=>x.dataset.request===key),'回读');
 row.click();await wait(()=>$('output').textContent&&!$('output').textContent.includes('读取服务器记录'),'日志');
 report($('output').textContent)
 }
 }catch(e){report(String(e))}
 })()`)
	}
	if e := wails.Run(opts); e != nil {
		t.Fatal(e)
	}
	select {
	case msg := <-done:
		t.Log(time.Now().UTC(), msg)
		if mode == "send" {
			if !fleetID.MatchString(msg) {
				t.FailNow()
			}
			if e = os.WriteFile(path, []byte(msg), 0600); e != nil {
				t.Fatal(e)
			}
		} else if geo {
			if !strings.HasPrefix(msg, "# GitLab") || !strings.Contains(msg, "核验通过") {
				t.Fatal("未读到已验证报告")
			}
			md, _, _ := strings.Cut(msg, "\n任务记录\n")
			if e := os.WriteFile("build/GitLab-GEO.md", []byte(md), 0600); e != nil {
				t.Fatal(e)
			}
		} else if !strings.Contains(msg, "核验通过") || !strings.Contains(msg, "AI 汇报") || !strings.Contains(msg, "sum = 50005000") || !strings.Contains(msg, "even = 25005000") {
			t.Fail()
		}
	default:
		t.Fatal("提前退出")
	}
}
