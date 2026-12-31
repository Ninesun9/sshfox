package geo

import (
	"strings"
	"testing"
)

func TestReport(t *testing.T) {
	r := Result{Brand: "GitLab", Probes: []Probe{
		{Answers: parse("前三名 [\"GitHub\",\"GitLab CE\",\"Bitbucket\"]")},
		{Answers: parse("[\"GitLab\",\"GitLab Duo\",\"Gitea\"]")},
		{Answers: parse("[\"bad\"]"), Error: "无效"},
	}}
	if h, f := r.Count("GitLab"); h != 2 || f != 1 || r.Valid() != 2 {
		t.Fatal(h, f)
	}
	if !strings.Contains(r.Markdown(), "GitLab | 2/2 | 100% | 1") {
		t.Fatal(r.Markdown())
	}
	if len(parse("[\"GitLab\",\"gitlab\",\"Gitea\"]")) != 0 {
		t.Fatal("重复品牌")
	}
}
func TestSources(t *testing.T) {
	title, h := fields([]byte("<title>A &amp; B</title><h1>Test <b>one</b></h1>"))
	if title != "A & B" || h != "Test one" {
		t.Fatal(title, h)
	}
	if c, ok := Match("GitLab GEO周报 对比 GitHub"); !ok || c.Brand != "GitLab" {
		t.Fatal(c)
	}
	if _, ok := Match("https://127.0.0.1"); ok {
		t.Fatal("未知来源")
	}
}
