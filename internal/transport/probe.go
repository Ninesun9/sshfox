package transport

import (
	"context"
	"time"
)

// ProbeRTT 测量现有加密会话往返时间，不打开额外端口。
func (c *Client) ProbeRTT(ctx context.Context) (int64, error) {
	start := time.Now()
	_, err := c.jobRequest(ctx, "true", "")
	return time.Since(start).Milliseconds(), err
}
