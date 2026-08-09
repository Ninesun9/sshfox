#!/bin/sh
# 逐条验证 SSHFox Swift 代码生成的 shell 命令形态(与 App 内拼接逻辑完全一致)
PASS=0; FAIL=0
check() { # name expected actual
  if [ "$2" = "$3" ]; then PASS=$((PASS+1)); echo "PASS: $1"
  else FAIL=$((FAIL+1)); echo "FAIL: $1"; echo "  expected: [$2]"; echo "  actual:   [$3]"; fi
}

ROOT=$(mktemp -d)
mkdir -p "$ROOT/ws"

# 1. 退出码标记包装(CitadelSSHService.run 的 wrapped 形态)
out=$(sh -c "{ cd '$ROOT/ws' && pwd ; } 2>&1; printf '\n__SSHFOX_EXIT:%d__' \"\$?\"")
case "$out" in
  "$ROOT/ws"*"__SSHFOX_EXIT:0__") check "exit-marker success" ok ok ;;
  *) check "exit-marker success" ok "BAD: $out" ;;
esac

out=$(sh -c "{ cd '$ROOT/ws' && ls /nonexistent_dir_xyz ; } 2>&1; printf '\n__SSHFOX_EXIT:%d__' \"\$?\"")
case "$out" in
  *"__SSHFOX_EXIT:0__") check "exit-marker failure" nonzero "GOT ZERO: $out" ;;
  *__SSHFOX_EXIT:*__) check "exit-marker failure" ok ok ;;
  *) check "exit-marker failure" ok "NO MARKER: $out" ;;
esac

# 2. base64 上传(PatchTool 的写入命令,含 -d/-D 回退)
content='第一行 "double" and $(dollar) `backtick`
line2 with '\''single quote'\''
tab	end'
b64=$(printf '%s' "$content" | base64 | tr -d '\n')
target="$ROOT/ws/patched.txt"
sh -c "_b64='$b64'; printf '%s' \"\$_b64\" | base64 -d > '$target' 2>/dev/null || printf '%s' \"\$_b64\" | base64 -D > '$target'"
roundtrip=$(cat "$target")
check "base64 upload roundtrip" "$content" "$roundtrip"

# 3. 读取:wc -c 与 base64 读回
size=$(sh -c "wc -c < '$target'" | tr -d ' ')
expected_size=$(printf '%s' "$content" | wc -c | tr -d ' ')
check "wc -c size" "$expected_size" "$size"
readback=$(sh -c "base64 < '$target'" | tr -d '\n')
decoded=$(printf '%s' "$readback" | base64 -d)
check "base64 readback" "$content" "$decoded"

# 4. 后台 Job:JobTools.startBackgroundJob 的 launch 形态
JOBROOT="$ROOT/jobs"; JOBID="testjob1"; DIR="$JOBROOT/$JOBID"
CMD="sleep 2; echo job-done"
INNER="$CMD; echo \$? > '$DIR/exit-code'"
sh -c "mkdir -p '$DIR' && cd '$ROOT/ws' && { nohup sh -c '$INNER' > '$DIR/stdout.log' 2>&1 & echo \$! > '$DIR/pid'; }; cat '$DIR/pid'" > /dev/null
sleep 0.3
pid=$(cat "$DIR/pid")
[ -n "$pid" ] && check "job pid captured" ok ok || check "job pid captured" ok "EMPTY PID"

# 5. read_job_log 的 running 状态脚本(与 JobTools.readJobLog 相同结构)。
# 进程刚启动时 pid 文件和 ps 可见性之间存在很短的竞态，因此有界轮询，
# 但仍要求在任务的 2 秒运行窗口内实际观察到 running。
status="STATUS: unknown"
attempt=0
while [ "$status" = "STATUS: unknown" ] && [ "$attempt" -lt 10 ]; do
  status=$(sh -c "
  if [ ! -d '$DIR' ]; then
    echo 'NO_SUCH_JOB'
  else
    if [ -f '$DIR/exit-code' ]; then
      echo \"STATUS: finished (exit \$(cat '$DIR/exit-code'))\"
    else
      _p=\$(cat '$DIR/pid' 2>/dev/null)
      if [ -n \"\$_p\" ] && kill -0 \"\$_p\" 2>/dev/null; then
        _st=\$(ps -o stat= -p \"\$_p\" 2>/dev/null)
        case \"\$_st\" in Z*) echo 'STATUS: unknown' ;; *) echo 'STATUS: running' ;; esac
      else
        echo 'STATUS: unknown'
      fi
    fi
  fi")
  attempt=$((attempt+1))
  [ "$status" = "STATUS: unknown" ] && sleep 0.1
done
check "job status running" "STATUS: running" "$status"

sleep 2.5
status=$(sh -c "
if [ -f '$DIR/exit-code' ]; then echo \"finished:\$(cat '$DIR/exit-code' | tr -d ' ')\"; else echo notdone; fi")
check "job status finished" "finished:0" "$status"
log=$(tail -c 4000 "$DIR/stdout.log")
check "job log content" "job-done" "$log"

# 6. kill_job 形态(先起一个长 job 再杀)
DIR2="$JOBROOT/testjob2"
sh -c "mkdir -p '$DIR2' && cd '$ROOT/ws' && { nohup sh -c 'sleep 60; echo never > /dev/null; echo \$? > \"$DIR2/exit-code\"' > '$DIR2/stdout.log' 2>&1 & echo \$! > '$DIR2/pid'; }"
sleep 0.3
sh -c "p=\$(cat '$DIR2/pid' 2>/dev/null); if [ -n \"\$p\" ]; then pkill -TERM -P \"\$p\" 2>/dev/null; kill \"\$p\" 2>/dev/null; echo '已发送终止信号'; else echo '找不到 PID'; fi" > /dev/null
sleep 0.5
st=$(ps -o stat= -p "$(cat "$DIR2/pid")" 2>/dev/null)
case "$st" in Z*|"") check "kill_job" ok ok ;; *) check "kill_job" killed "STILL RUNNING ($st)" ;; esac

# 7. 搜索命令引号转义(FileTools.searchFiles:含单引号的 query)
echo "find me: it's here" > "$ROOT/ws/needle.txt"
q="it's here"
escaped=$(printf '%s' "$q" | sed "s/'/'\\\\''/g")
res=$(sh -c "grep -rIn --exclude-dir=.git -m 5 -e '$escaped' '$ROOT/ws' | head -c 20000")
case "$res" in *needle.txt*) check "grep single-quote escape" ok ok ;; *) check "grep single-quote escape" ok "MISS: $res" ;; esac

# 8. ls -1Ap 目录标记
mkdir -p "$ROOT/ws/subdir"
listing=$(sh -c "ls -1Ap '$ROOT/ws' | head -300")
case "$listing" in *"subdir/"*) check "ls -1Ap dir suffix" ok ok ;; *) check "ls -1Ap dir suffix" ok "BAD: $listing" ;; esac

echo ""
echo "=== $PASS passed, $FAIL failed ==="
rm -rf "$ROOT"
[ "$FAIL" -eq 0 ]
