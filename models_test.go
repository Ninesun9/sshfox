package main

import (
	"fmt"
	"io"
	"net/http"
	"net/http/httptest"
	"os"
	"path/filepath"
	"strings"
	"testing"
)

func TestModelWorkflow(t *testing.T) {
	a := NewApp(filepath.Join(t.TempDir(), "hosts.json"))
	defer a.cancel()
	srv := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		b, _ := io.ReadAll(r.Body)
		if r.URL.Path != "/v1/chat/completions" || r.Header.Get("Authorization") != "Bearer test-only-token" || !strings.Contains(string(b), "model-1") {
			t.Error("请求配置不正确")
		}
		w.Header().Set("Content-Type", "text/event-stream")
		fmt.Fprintln(w, `data: {"choices":[{"delta":{"content":"测试"}}]}`)
		fmt.Fprintln(w, `data: {"choices":[{"delta":{"content":"成功"}}]}`)
		fmt.Fprintln(w, "data: [DONE]")
	}))
	defer srv.Close()
	m := ModelProfile{Name: "本机", Base: srv.URL + "/v1/", Model: "model-1"}
	if err := a.TestModel(m, "test-only-token"); err != nil {
		t.Fatal(err)
	}
	if list, _ := a.Models(); len(list) != 0 {
		t.Fatal("测试不应保存")
	}
	id, e := a.SaveModel(m, "test-only-token")
	if e != nil {
		t.Fatal(e)
	}
	data, _ := os.ReadFile(a.modelPath())
	if strings.Contains(string(data), "test-only-token") {
		t.Fatal("明文密钥")
	}
	list, e := a.Models()
	if e != nil || len(list) != 1 || !list[0].Default {
		t.Fatal(list, e)
	}
	m = list[0]
	if e = a.TestModel(m, ""); e != nil {
		t.Fatal(e)
	}
	m.Base = srv.URL + "/changed"
	if _, e = a.SaveModel(m, ""); e == nil {
		t.Fatal("禁止复用密钥到新地址")
	}
	var streamed string
	a.event = func(_ string, d any) { streamed += d.(string) }
	result, e := a.PlanTask(id, []ChatMessage{{"user", "哪台适合编译"}}, "[]")
	if e != nil || result != "测试成功" || streamed != result {
		t.Fatal(result, e)
	}
	if e = a.DeleteModel(id); e != nil {
		t.Fatal(e)
	}
	if list, _ := a.Models(); len(list) != 0 {
		t.Fatal("未删除")
	}
}
