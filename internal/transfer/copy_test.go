package transfer

import (
	"bytes"
	"context"
	"errors"
	"io"
	"testing"
)

type shortWriter struct{}

func (shortWriter) Write(p []byte) (int, error) { return len(p) - 1, nil }

type cancelWriter struct {
	cancel context.CancelFunc
	bytes.Buffer
}

func (w *cancelWriter) Write(p []byte) (int, error) { w.cancel(); return w.Buffer.Write(p) }

func TestLargeUnicodePayloadAndProgress(t *testing.T) {
	source := bytes.Repeat([]byte("中文\x00\xff\r\n"), 500000)
	var target bytes.Buffer
	var progress int64
	n, err := Copy(context.Background(), &target, bytes.NewReader(source), func(n int64) { progress = n })
	if err != nil || n != int64(len(source)) || progress != n || !bytes.Equal(source, target.Bytes()) {
		t.Fatal("传输内容或进度错误", n, err)
	}
}
func TestCancellationStopsBeforeNextChunk(t *testing.T) {
	ctx, cancel := context.WithCancel(context.Background())
	defer cancel()
	target := &cancelWriter{cancel: cancel}
	n, err := Copy(ctx, target, bytes.NewReader(make([]byte, 1024*1024)), func(int64) {})
	if !errors.Is(err, context.Canceled) || n != 128*1024 {
		t.Fatal("取消未及时停止", n, err)
	}
}
func TestShortWriteIsFailure(t *testing.T) {
	_, err := Copy(context.Background(), shortWriter{}, bytes.NewReader([]byte("payload")), func(int64) {})
	if !errors.Is(err, io.ErrShortWrite) {
		t.Fatal("短写未报错", err)
	}
}
