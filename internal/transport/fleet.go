package transport

import (
	"context"
	"encoding/json"
	"errors"
)

type FleetQuery struct {
	Project, ID, Mode, Goal string
	At                      int64
	Weekly                  bool
	Scope                   map[string]string
}

func (c *Client) Fleet(ctx context.Context, q FleetQuery) (string, error) {
	b, e := json.Marshal(q)
	if e != nil {
		return "", e
	}
	out, e := c.jobRequest(ctx, "/usr/local/bin/sshfox-controller request", string(b))
	if e != nil || !json.Valid([]byte(out)) {
		return "", errors.New("总管未确认，请刷新检查，勿重复提交")
	}
	return out, nil
}
