package transport

import (
	"testing"
	"time"
)

func TestInvalidSamples(t *testing.T) {
	for _, s := range []string{"", "0 0 1 2", "NaN 4 2 1", "1 2 -1 0", "1 2 3", "Inf 1 1 1", "1 2 3 4 5"} {
		if _, err := parseResources(s); err == nil {
			t.Fatal(s)
		}
	}
}

func TestMetricDeltas(t *testing.T) {
	c := Client{}
	now := time.Now()
	base := "1\n8\n1000\n2000\n"
	first, e := c.decode(base+"cpu 100 50\nnet 100 100", now)
	if e != nil || first.CPU != nil || first.Up != nil {
		t.Fatal(first, e)
	}
	second, e := c.decode(base+"cpu 200 75\nnet 600 1100\ngpu 0 65 4096 8192\ngpu 1 20 50 100", now.Add(5*time.Second))
	if e != nil || *second.CPU != 75 || *second.Down != 100 || *second.Up != 200 || len(second.GPUs) != 2 {
		t.Fatal(second, e)
	}
	reset, _ := c.decode(base+"cpu 2 1\nnet 1 0\ngpu N/A 0 2", now.Add(10*time.Second))
	if reset.CPU != nil || reset.Up != nil || len(reset.GPUs) != 0 {
		t.Fatal(reset)
	}
}
