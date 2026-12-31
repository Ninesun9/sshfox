package transport

import (
	"context"
	"fmt"
	"net"
	"net/http"
	"sshfoxwin/internal/domain"
	"time"
)

// 验证指定已授权节点间的双跳连接，不创建监听器。
func (c *Client) CheckRoute(ctx context.Context, h domain.Host, auth Auth, verify func(HostKey) error) ([]int64, error) {
	start := time.Now()
	exit, e := dialUsing(ctx, h, auth, verify, c.ssh.DialContext)
	if e != nil {
		return nil, e
	}
	defer exit.Close()
	times := []int64{time.Since(start).Milliseconds()}
	for range 2 {
		start = time.Now()
		tr := &http.Transport{DisableKeepAlives: true, DialContext: func(ctx context.Context, network, addr string) (net.Conn, error) {
			return exit.ssh.DialContext(ctx, network, addr)
		}}
		cl := http.Client{Transport: tr, Timeout: 12 * time.Second, CheckRedirect: func(*http.Request, []*http.Request) error { return http.ErrUseLastResponse }}
		req, _ := http.NewRequestWithContext(ctx, "HEAD", "https://example.com/", nil)
		res, err := cl.Do(req)
		if err != nil {
			return times, err
		}
		res.Body.Close()
		if res.StatusCode < 200 || res.StatusCode >= 400 {
			return times, fmt.Errorf("HTTP %d", res.StatusCode)
		}
		times = append(times, time.Since(start).Milliseconds())
	}
	return times, nil
}

// DialHome 只经过已验证的中继连接其回环端口，再单独验证家庭主机。
func (c *Client) DialHome(ctx context.Context, h domain.Host, auth Auth, verify func(HostKey) error) (*Client, error) {
	if h.RelayID == "" || h.Address != "127.0.0.1" || h.Port < 1024 {
		return nil, fmt.Errorf("家庭中继参数无效")
	}
	return dialUsing(ctx, h, auth, verify, c.ssh.DialContext)
}
