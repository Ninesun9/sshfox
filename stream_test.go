package main

import (
	"context"
	"fmt"
	"net/http"
	"net/http/httptest"
	"testing"
)

func TestStreamMustFinish(t *testing.T) {
	for _, tc := range []struct {
		end string
		ok  bool
	}{
		{"", false}, {"[DONE]", true}, {`{"choices":[{"finish_reason":"stop"}]}`, true}, {`{"choices":[{"finish_reason":"length"}]}` + "\ndata: [DONE]", false},
	} {
		srv := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
			w.Header().Set("Content-Type", "text/event-stream")
			fmt.Fprintln(w, `data: {"choices":[{"delta":{"content":"片段"}}]}`)
			if tc.end != "" {
				fmt.Fprintln(w, "data: "+tc.end)
			}
		}))
		out, e := requestChat(context.Background(), modelSecret{ModelProfile{Base: srv.URL}, ""}, nil, nil)
		srv.Close()
		if (e == nil) != tc.ok || (!tc.ok && out != "") {
			t.Fatalf("结束标记 %q: %s %v", tc.end, out, e)
		}
	}
}
