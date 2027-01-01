package main

import (
	"context"
	"errors"
	"os"
	"path/filepath"
	"sshfoxwin/internal/transport"
	"strconv"
	"testing"
)

func TestCompletedTransfersNeverHideActive(t *testing.T) {
	a := NewApp(filepath.Join(t.TempDir(), "hosts.json"))
	defer a.cancel()
	a.transfers["active"] = &transferJob{TransferInfo: TransferInfo{ID: "active", Status: "running"}}
	for i := range 30 {
		id := strconv.Itoa(i)
		a.transfers[id] = &transferJob{TransferInfo: TransferInfo{ID: id, Status: "running"}}
		a.transferUpdate(id, func(j *transferJob) { j.Status = "completed" })
	}
	if len(a.GetState().Transfers) != 21 || a.transfers["active"] == nil || a.transfers["29"] == nil || a.transfers["0"] != nil {
		t.Fatal("传输保留范围不符")
	}
}

func upload(ctx context.Context, f *transport.Files, local, remote string, progress func(int64), cleanup func(string)) error {
	info, err := os.Stat(local)
	if err != nil {
		return err
	}
	return uploadVersion(ctx, f, local, remote, info, progress, cleanup)
}
func download(ctx context.Context, f *transport.Files, remote, local string, progress func(int64)) error {
	info, err := f.Lstat(remote)
	if err != nil {
		return err
	}
	return downloadVersion(ctx, f, remote, local, info, progress)
}
func TestTransferChangedSource(t *testing.T) {
	a, _, id := connectedApp(t)
	f, err := a.fileService(id)
	if err != nil {
		t.Fatal(err)
	}
	local := filepath.Join(t.TempDir(), "source")
	write := func(body string) {
		if e := os.WriteFile(local, []byte(body), 0600); e != nil {
			t.Fatal(e)
		}
	}
	put := func(body string) {
		w, e := f.CreateExclusive("/file")
		if e != nil {
			t.Fatal(e)
		}
		if _, e = w.Write([]byte(body)); e != nil {
			t.Fatal(e)
		}
		if e = w.Close(); e != nil {
			t.Fatal(e)
		}
	}
	progress := func(int64) {}
	ctx := context.Background()
	write("old")
	put("01234567890")
	expected, e := f.Lstat("/file")
	if e != nil {
		t.Fatal(e)
	}
	for _, content := range []string{"short", "larger than eleven", ""} {
		if e = f.Remove("/file"); e != nil {
			t.Fatal(e)
		}
		put(content)
		if e = downloadVersion(ctx, f, "/file", local, expected, progress); !errors.Is(e, errChanged) {
			t.Fatal(e)
		}
		if got, _ := os.ReadFile(local); string(got) != "old" {
			t.Fatal("覆盖了原件")
		}
	}
	if e = download(ctx, f, "/file", local, progress); e != nil {
		t.Fatal(e)
	}
	if b, e := os.ReadFile(local); e != nil || len(b) != 0 {
		t.Fatal("空文件下载失败")
	}
	expected, e = os.Stat(local)
	if e != nil {
		t.Fatal(e)
	}
	write("grew")
	if e = uploadVersion(ctx, f, local, "/other", expected, progress, nil); !errors.Is(e, errChanged) {
		t.Fatal(e)
	}
	if _, e = f.Lstat("/other"); !os.IsNotExist(e) {
		t.Fatal("发布了变更的文件")
	}
}
