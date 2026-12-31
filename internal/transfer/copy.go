package transfer

import (
	"context"
	"io"
	"time"
)

// 固定大小缓冲，进度最多每 100ms 推送一次，避免大文件占满内存或刷爆界面。
func Copy(ctx context.Context, dst io.Writer, src io.Reader, progress func(int64)) (int64, error) {
	buffer := make([]byte, 128*1024)
	var total int64
	last := time.Now()
	for {
		if err := ctx.Err(); err != nil {
			return total, err
		}
		n, readErr := src.Read(buffer)
		if n > 0 {
			if err := ctx.Err(); err != nil {
				return total, err
			}
			written, err := dst.Write(buffer[:n])
			total += int64(written)
			if err != nil {
				return total, err
			}
			if written != n {
				return total, io.ErrShortWrite
			}
			if time.Since(last) >= 100*time.Millisecond {
				progress(total)
				last = time.Now()
			}
		}
		if readErr != nil {
			progress(total)
			if readErr == io.EOF {
				return total, nil
			}
			return total, readErr
		}
	}
}
