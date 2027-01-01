package controller

import (
	"encoding/json"
	"fmt"
	"io"
	"net"
	"os"
	"regexp"
	"sshfoxwin/internal/transport"
	"strings"
	"time"
)

const socket = "/run/sshfox-controller/control"

const root = "/var/lib/sshfox-controller/"

func Run() {
	if len(os.Args) == 2 && os.Args[1] == "request" {
		c, e := net.DialTimeout("unix", socket, 3*time.Second)
		if e != nil {
			os.Exit(1)
		}
		defer c.Close()
		c.SetDeadline(time.Now().Add(9 * time.Second))
		var j task
		if json.NewDecoder(io.LimitReader(os.Stdin, transport.MaxFleetRequest)).Decode(&j) != nil {
			os.Exit(2)
		}
		if json.NewEncoder(c).Encode(j) != nil {
			os.Exit(2)
		}
		reply, err := io.ReadAll(io.LimitReader(c, transport.MaxFleetResponse+1))
		if err != nil || len(reply) > transport.MaxFleetResponse || !json.Valid(reply) {
			os.Exit(2)
		}
		if _, err = os.Stdout.Write(reply); err != nil {
			os.Exit(2)
		}
		return
	}
	keys := map[string]*transport.Lease{}
	ctl := controller{beats: map[string]beat{}, request: func(n transport.Worker, op string) (string, int) { return keys[n.ID].Request(n, op) }}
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
			keys[n.ID] = key
			if os.WriteFile("/run/sshfox-controller/"+n.ID+".pub", key.Public(), 0600) != nil {
				os.Exit(4)
			}
		}
	}
	var err error
	ctl.queue, err = openQueue(root)
	if err != nil {
		fmt.Fprintln(os.Stderr, "无法载入任务队列", err)
		os.Exit(4)
	}
	for _, n := range ctl.Nodes {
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

var samplePattern = regexp.MustCompile("^[0-9]+ [0-9]+[.][0-9]+ [0-9]+$")

func (a *controller) poll(n transport.Worker) {
	ticker := time.NewTicker(30 * time.Second)
	defer ticker.Stop()
	for {
		var raw string
		if n.Local {
			cpu, _ := os.ReadFile("/proc/cpuinfo")
			load, _ := os.ReadFile("/proc/loadavg")
			mem, _ := os.ReadFile("/proc/meminfo")
			var kb int64
			for _, line := range strings.Split(string(mem), "\n") {
				if strings.HasPrefix(line, "MemAvailable:") {
					fmt.Sscanf(line, "MemAvailable: %d", &kb)
				}
			}
			raw = fmt.Sprintf("%d %s %d", strings.Count(string(cpu), "processor"), strings.Split(string(load), " ")[0], kb/1024)
		} else {
			out, code := a.request(n, "sample")
			if code == 0 {
				raw = out
			}
		}
		var b beat
		if samplePattern.MatchString(raw) {
			_, e := fmt.Sscan(raw, &b.Cores, &b.Load, &b.Memory)
			b.Online = e == nil && b.Cores > 0 && b.Memory > 0
		}
		a.mu.Lock()
		if b.Online {
			b.At = time.Now().Unix()
		} else {
			b.At = a.beats[n.ID].At
		}
		a.beats[n.ID] = b
		a.mu.Unlock()
		<-ticker.C
	}
}
