package main

import (
	"bytes"
	"encoding/json"
	"fmt"
	"io"
	"net"
	"net/http"
	"os"
	"regexp"
	"sshfoxwin/internal/transport"
	"strings"
	"sync"
	"time"
)

const socket = "/run/sshfox-controller/control"

const root = "/var/lib/sshfox-controller/"

type config struct {
	Base, Model, Key string
	Fleet            registry
}
type registry struct {
	Nodes  []transport.Worker
	Grants map[string]map[string]string
}
type controller struct {
	config
	registry
	keys  map[string]*transport.Lease
	mu    sync.Mutex
	beats map[string]beat
}
type task struct {
	Project, ID, Mode, Goal string
	At                      int64
	Weekly                  bool
	Scope                   map[string]string
}

var valid = regexp.MustCompile("^[0-9a-f]{32}$")

func main() {
	if len(os.Args) == 2 && os.Args[1] == "request" {
		c, e := net.DialTimeout("unix", socket, 3*time.Second)
		if e != nil {
			os.Exit(1)
		}
		defer c.Close()
		c.SetDeadline(time.Now().Add(9 * time.Second))
		var j task
		if json.NewDecoder(io.LimitReader(os.Stdin, 16384)).Decode(&j) != nil {
			os.Exit(2)
		}
		if json.NewEncoder(c).Encode(j) != nil {
			os.Exit(2)
		}
		io.Copy(os.Stdout, io.LimitReader(c, 8192))
		return
	}
	ctl := controller{keys: map[string]*transport.Lease{}, beats: map[string]beat{}}
	if json.NewDecoder(os.Stdin).Decode(&ctl.config) != nil || !strings.HasPrefix(ctl.Base, "https://") || ctl.Key == "" {
		os.Exit(2)
	}
	os.Stdin.Close()
	ctl.registry = ctl.Fleet
	if len(ctl.Nodes) == 0 {
		os.Exit(3)
	}
	for _, n := range ctl.Nodes {
		if !valid.MatchString(n.ID) {
			os.Exit(3)
		}
		if !n.Local {
			key, err := transport.PersistentLease(root + n.ID + ".seed")
			if err != nil {
				os.Exit(4)
			}
			ctl.keys[n.ID] = key
			if os.WriteFile("/run/sshfox-controller/"+n.ID+".pub", key.Public(), 0600) != nil {
				os.Exit(4)
			}
		}
		go ctl.poll(n)
	}
	os.Remove(socket)
	ln, e := net.Listen("unix", socket)
	if e != nil {
		os.Exit(5)
	}
	go ctl.loop()
	for {
		c, e := ln.Accept()
		if e != nil {
			os.Exit(6)
		}
		ctl.handle(c)
		c.Close()
	}
}

type choice struct {
	Node   int
	Reason string
}

func (a *controller) complete(prompt string) (string, error) {
	var answer string
	body, _ := json.Marshal(map[string]any{"model": a.Model, "stream": false, "max_tokens": 900, "messages": []map[string]string{{"role": "user", "content": prompt}}})
	req, e := http.NewRequest("POST", a.Base+"/chat/completions", bytes.NewReader(body))
	if e != nil {
		return answer, e
	}
	req.Header.Set("Content-Type", "application/json")
	req.Header.Set("Authorization", "Bearer "+a.Key)
	cli := http.Client{Timeout: 65 * time.Second, CheckRedirect: func(*http.Request, []*http.Request) error { return http.ErrUseLastResponse }}
	resp, e := cli.Do(req)
	if e != nil {
		return answer, fmt.Errorf("模型网络失败")
	}
	defer resp.Body.Close()
	if resp.StatusCode != 200 {
		return answer, fmt.Errorf("模型 HTTP %d", resp.StatusCode)
	}
	var result struct {
		Choices []struct{ Message struct{ Content string } }
	}
	if json.NewDecoder(io.LimitReader(resp.Body, 256<<10)).Decode(&result) != nil || len(result.Choices) == 0 {
		return answer, fmt.Errorf("模型响应异常")
	}
	return result.Choices[0].Message.Content, nil
}
func (a *controller) ask(prompt string) (choice, error) {
	var answer choice
	s, e := a.complete(prompt + "。仅输出 JSON 对象，格式为 {\"node\":整数,\"reason\":\"一句中文，最多80字\"}，不要输出其他内容。")
	if e != nil {
		return answer, e
	}
	start, end := strings.Index(s, "{"), strings.LastIndex(s, "}")
	if start < 0 || end <= start || json.Unmarshal([]byte(s[start:end+1]), &answer) != nil || strings.TrimSpace(answer.Reason) == "" {
		return answer, fmt.Errorf("模型未返回有效决策")
	}
	answer.Reason = strings.Join(strings.Fields(answer.Reason), " ")
	if len([]rune(answer.Reason)) > 180 {
		return choice{}, fmt.Errorf("决策过长")
	}
	return answer, nil
}
