#!/bin/sh
# 逐条验证 SSHFox Swift 代码生成的 shell 命令形态(与 App 内拼接逻辑完全一致)
PASS=0; FAIL=0
check() { # name expected actual
  if [ "$2" = "$3" ]; then PASS=$((PASS+1)); echo "PASS: $1"
  else FAIL=$((FAIL+1)); echo "FAIL: $1"; echo "  expected: [$2]"; echo "  actual:   [$3]"; fi
}

ROOT=$(mktemp -d)
mkdir -p "$ROOT/ws"

# 1. 退出码标记包装(CitadelSSHService.wrap 的形态:命令前后是换行,cwd 包住整条命令)
wrap() { # command [cwd]
  if [ -n "$2" ]; then
    printf '{ cd %s && (\n%s\n); } 2>&1; printf '"'"'\\n__SSHFOX_EXIT:%%d__'"'"' "$?"' "'$2'" "$1"
  else
    printf '(\n%s\n) 2>&1; printf '"'"'\\n__SSHFOX_EXIT:%%d__'"'"' "$?"' "$1"
  fi
}
out=$(sh -c "$(wrap 'pwd' "$ROOT/ws")")
case "$out" in
  "$ROOT/ws"*"__SSHFOX_EXIT:0__") check "exit-marker success" ok ok ;;
  *) check "exit-marker success" ok "BAD: $out" ;;
esac

out=$(sh -c "$(wrap 'ls /nonexistent_dir_xyz' "$ROOT/ws")")
case "$out" in
  *"__SSHFOX_EXIT:0__") check "exit-marker failure" nonzero "GOT ZERO: $out" ;;
  *__SSHFOX_EXIT:*__) check "exit-marker failure" ok ok ;;
  *) check "exit-marker failure" ok "NO MARKER: $out" ;;
esac

# 同一行形态下会语法错误的三种常见写法:行尾注释、后台 &、行尾分号
for c in 'ls / # list' 'sleep 0 &' 'echo hi;'; do
  out=$(sh -c "$(wrap "$c" "$ROOT/ws")" 2>&1)
  case "$out" in
    *"__SSHFOX_EXIT:0__") check "exit-marker survives [$c]" ok ok ;;
    *) check "exit-marker survives [$c]" ok "BAD: $out" ;;
  esac
done

# 命令里的 exit 不能把整个 shell 退掉:输出和退出码都必须拿得到(子 shell 包裹)
for c in 'echo BEFORE_EXIT; exit 3' 'echo BEFORE_EXIT; false || exit 3'; do
  out=$(sh -c "$(wrap "$c" "$ROOT/ws")" 2>&1)
  case "$out" in
    *BEFORE_EXIT*"__SSHFOX_EXIT:3__") check "exit inside command keeps output [$c]" ok ok ;;
    *) check "exit inside command keeps output [$c]" ok "BAD: $out" ;;
  esac
done
out=$(sh -c "$(wrap 'echo NO_CWD; exit 4')" 2>&1)
case "$out" in
  *NO_CWD*"__SSHFOX_EXIT:4__") check "exit inside command keeps output (no cwd)" ok ok ;;
  *) check "exit inside command keeps output (no cwd)" ok "BAD: $out" ;;
esac

# cd 失败时后面的命令一条都不能跑(原来的 `cd X && a; b` 会在家目录里跑 b)
out=$(sh -c "$(wrap 'echo SHOULD_NOT_RUN_A; echo SHOULD_NOT_RUN_B' "$ROOT/missing")" 2>&1)
case "$out" in
  *SHOULD_NOT_RUN*) check "cd failure stops whole command" ok "RAN: $out" ;;
  *__SSHFOX_EXIT:0__) check "cd failure stops whole command" nonzero "GOT ZERO" ;;
  *__SSHFOX_EXIT:*__) check "cd failure stops whole command" ok ok ;;
  *) check "cd failure stops whole command" ok "NO MARKER: $out" ;;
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

# ---------------------------------------------------------------------------
# 以下对应改版后的命令构造器。每一条都必须与 Swift 里的拼接逐字一致,
# 改了 Swift 就要改这里——单元测试只能验字符串,验不了它在真 shell 上跑不跑得通。
# 测试机 /bin/sh 常常是 dash,比 bash 严格,正是要覆盖的场景。
# ---------------------------------------------------------------------------

# 9. PathGuard.canonicalizeCommand:根与目标合并成一次解析,失败回哨兵
mkdir -p "$ROOT/ws/real"
ln -sfn /etc "$ROOT/ws/escape"
ln -sfn "$ROOT/ws/real" "$ROOT/ws/inside"

canon() { # root target
  sh -c "{ realpath '$1' 2>/dev/null || echo __SSHFOX_UNRESOLVED__; realpath '$2' 2>/dev/null || echo __SSHFOX_UNRESOLVED__; }"
}
out=$(canon "$ROOT/ws" "$ROOT/ws/inside")
lines=$(printf '%s\n' "$out" | wc -l | tr -d ' ')
check "canonicalize returns two lines" 2 "$lines"
case "$out" in *"/real"*) check "canonicalize resolves inside symlink" ok ok ;; *) check "canonicalize resolves inside symlink" ok "BAD: $out" ;; esac

out=$(canon "$ROOT/ws" "$ROOT/ws/escape")
case "$out" in *"/etc"*) check "canonicalize exposes escaping symlink" ok ok ;; *) check "canonicalize exposes escaping symlink" ok "BAD: $out" ;; esac

# 不存在的路径:BSD realpath 直接失败(回哨兵),GNU realpath 会把最后一段原样接上并成功。
# 两种都可以接受——安全性要求的是"绝不能解析成工作区之外",而不是"必须失败"。
out=$(canon "$ROOT/ws" "$ROOT/ws/ghost")
tgt=$(printf '%s\n' "$out" | tail -1)
case "$tgt" in
  __SSHFOX_UNRESOLVED__|"$ROOT/ws"/*) check "canonicalize keeps missing path inside root" ok ok ;;
  *) check "canonicalize keeps missing path inside root" ok "ESCAPED: $tgt" ;;
esac

# 关键的一条:经由逃逸符号链接的**不存在**路径,两个平台都必须被挡下——
# BSD 回哨兵,GNU 解析成 /etc/ghost。无论哪种,都不能落在工作区内。
out=$(canon "$ROOT/ws" "$ROOT/ws/escape/ghost")
tgt=$(printf '%s\n' "$out" | tail -1)
case "$tgt" in
  "$ROOT/ws"|"$ROOT/ws"/*) check "canonicalize rejects escape via missing tail" ok "LEAKED INSIDE: $tgt" ;;
  *) check "canonicalize rejects escape via missing tail" ok ok ;;
esac

# 目标即根时只解析一次
out=$(sh -c "realpath '$ROOT/ws' 2>/dev/null || echo __SSHFOX_UNRESOLVED__")
lines=$(printf '%s\n' "$out" | wc -l | tr -d ' ')
check "canonicalize root-only is single line" 1 "$lines"

# 10. RemoteFile.readCommand:大小判定与内容读取合并成一条
rf="$ROOT/ws/read.txt"
printf 'hello 世界' > "$rf"
expected_sz=$(wc -c < "$rf" | tr -d ' ')
out=$(sh -c "sz=\$(wc -c < '$rf' | tr -d ' ') || exit 1; echo \"__SSHFOX_SIZE__:\$sz\"; if [ \"\$sz\" -le 1000 ]; then base64 < '$rf'; fi")
case "$out" in "__SSHFOX_SIZE__:$expected_sz"*) check "read command emits size marker" ok ok ;; *) check "read command emits size marker" ok "BAD: $out" ;; esac
body=$(printf '%s\n' "$out" | tail -n +2 | tr -d '\n')
check "read command body decodes" "hello 世界" "$(printf '%s' "$body" | base64 -d)"

# 超限时只回大小,不传正文(否则几十 MB 会被拖过手机网络)
out=$(sh -c "sz=\$(wc -c < '$rf' | tr -d ' ') || exit 1; echo \"__SSHFOX_SIZE__:\$sz\"; if [ \"\$sz\" -le 2 ]; then base64 < '$rf'; fi")
lines=$(printf '%s\n' "$out" | wc -l | tr -d ' ')
check "read command withholds body when too large" 1 "$lines"

# 文件不存在时必须非零退出,不能把 stderr 当成内容
sh -c "sz=\$(wc -c < '$ROOT/ws/nope.txt') || exit 1; echo ok" >/dev/null 2>&1
check "read command fails on missing file" 1 "$?"

# 11. RemoteFile.commitCommand:解码 + 字节校验 + 覆盖 + 清理,一条命令
payload='patched 内容 with $(dollar) and `tick`'
b64file="$ROOT/up.b64"; binfile="$ROOT/up.bin"; dst="$ROOT/ws/commit.txt"
printf 'original' > "$dst"
printf '%s' "$payload" | base64 | tr -d '\n' > "$b64file"
n=$(printf '%s' "$payload" | wc -c | tr -d ' ')
sh -c "
if base64 -d < '$b64file' > '$binfile' 2>/dev/null || base64 -D < '$b64file' > '$binfile' 2>/dev/null; then
  actual=\$(wc -c < '$binfile' | tr -d ' ')
  if [ \"\$actual\" != \"$n\" ]; then
    echo \"__SSHFOX_SIZE_MISMATCH__:\$actual\"
  elif [ -L '$dst' ]; then
    echo 'symlink refused'
  elif cat '$binfile' > '$dst'; then
    echo '__SSHFOX_WROTE_OK__'
  else
    echo 'write failed'
  fi
else
  echo '__SSHFOX_DECODE_FAILED__'
fi
rm -f '$b64file' '$binfile' 2>/dev/null
" > "$ROOT/commit.out"
check "commit writes payload" "$payload" "$(cat "$dst")"
case "$(cat "$ROOT/commit.out")" in *__SSHFOX_WROTE_OK__*) check "commit reports ok" ok ok ;; *) check "commit reports ok" ok "BAD: $(cat "$ROOT/commit.out")" ;; esac
[ -f "$b64file" ] || [ -f "$binfile" ]; check "commit cleans temp files" 1 "$?"

# 字节数不符时必须放弃写入,目标文件保持原样
printf 'keepme' > "$dst"
printf '%s' "$payload" | base64 | tr -d '\n' > "$b64file"
sh -c "
if base64 -d < '$b64file' > '$binfile' 2>/dev/null || base64 -D < '$b64file' > '$binfile' 2>/dev/null; then
  actual=\$(wc -c < '$binfile' | tr -d ' ')
  if [ \"\$actual\" = \"999999\" ]; then cat '$binfile' > '$dst'; echo ok; else echo \"__SSHFOX_SIZE_MISMATCH__:\$actual\"; fi
else
  echo '__SSHFOX_DECODE_FAILED__'
fi
rm -f '$b64file' '$binfile' 2>/dev/null
" > "$ROOT/commit2.out"
check "commit aborts on size mismatch" "keepme" "$(cat "$dst")"
case "$(cat "$ROOT/commit2.out")" in *__SSHFOX_SIZE_MISMATCH__*) check "commit reports mismatch" ok ok ;; *) check "commit reports mismatch" ok "BAD" ;; esac

# 目标是符号链接时必须拒绝:`cat >` 会顺着链接写到工作区外
mkdir -p "$ROOT/outside"
ln -s "$ROOT/outside/pwned" "$ROOT/ws/link.txt"
printf '%s' "$payload" | base64 | tr -d '\n' > "$b64file"
lnk="$ROOT/ws/link.txt"
sh -c "
if base64 -d < '$b64file' > '$binfile' 2>/dev/null || base64 -D < '$b64file' > '$binfile' 2>/dev/null; then
  actual=\$(wc -c < '$binfile' | tr -d ' ')
  if [ \"\$actual\" != \"$n\" ]; then
    echo \"__SSHFOX_SIZE_MISMATCH__:\$actual\"
  elif [ -L '$lnk' ]; then
    echo 'symlink refused'
  elif cat '$binfile' > '$lnk'; then
    echo '__SSHFOX_WROTE_OK__'
  else
    echo 'write failed'
  fi
else
  echo '__SSHFOX_DECODE_FAILED__'
fi
rm -f '$b64file' '$binfile' 2>/dev/null
" > "$ROOT/commit3.out"
[ -e "$ROOT/outside/pwned" ]; check "commit refuses symlink target" 1 "$?"

# create_file 的存在性探测:悬空符号链接必须判成 EXISTS
probe_out=$(sh -c "if [ ! -d '$ROOT/ws' ]; then echo NO_PARENT; elif [ -e '$lnk' ] || [ -L '$lnk' ]; then echo EXISTS; else echo FREE; fi")
check "create_file probe treats dangling symlink as existing" "EXISTS" "$probe_out"

# 12. PatchTool.backupScript:拒绝符号链接、700 权限、自忽略 .gitignore、滚动清理
backup_script() { # ws src dst keep
  _d="$1/.sshfox/backups"
  cat <<EOS
if [ -L '$1/.sshfox' ] || [ -L '$_d' ] || [ -L '$_d/.gitignore' ]; then
  echo '__SSHFOX_BACKUP_SYMLINK__'
elif mkdir -p -m 700 '$_d' && { [ -f '$_d/.gitignore' ] || printf '*\n' > '$_d/.gitignore'; } && cp -p '$2' '$3' && touch '$3'; then
  echo '__SSHFOX_BACKUP_OK__'
  (cd '$_d' && ls -1t 2>/dev/null | grep -v '^\.gitignore\$' | tail -n +$(($4 + 1)) | while IFS= read -r f; do rm -f -- "\$f"; done) 2>/dev/null
else
  echo '__SSHFOX_BACKUP_FAILED__'
fi
EOS
}
bdir="$ROOT/ws/.sshfox/backups"
src="$ROOT/ws/read.txt"
out=$(sh -c "$(backup_script "$ROOT/ws" "$src" "$bdir/1-aaa-read.txt" 3)")
check "backup reports OK" "__SSHFOX_BACKUP_OK__" "$out"
perm=$(ls -ld "$bdir" | cut -c1-10)
check "backup dir is 700" "drwx------" "$perm"
check "backup dir self-ignores" "*" "$(cat "$bdir/.gitignore")"
check "backup content copied" "$(cat "$src")" "$(cat "$bdir/1-aaa-read.txt")"
# 造若干备份,只保留最近 3 份(生产是 50,这里缩小验证逻辑)
i=1; while [ $i -le 5 ]; do printf 'x' > "$bdir/bak$i"; sleep 0.05; i=$((i+1)); done
sleep 0.05
sh -c "$(backup_script "$ROOT/ws" "$src" "$bdir/2-bbb-read.txt" 3)" >/dev/null
kept=$(ls -1 "$bdir" | grep -v '^\.gitignore$' | wc -l | tr -d ' ')
check "backup rotation keeps newest N" 3 "$kept"
check "backup rotation keeps the new backup" 1 "$([ -f "$bdir/2-bbb-read.txt" ] && echo 1 || echo 0)"
check "backup rotation spares .gitignore" 1 "$([ -f "$bdir/.gitignore" ] && echo 1 || echo 0)"
# 源文件不存在:必须报失败,不能谎称有备份
out=$(sh -c "$(backup_script "$ROOT/ws" "$ROOT/ws/no-such-file" "$bdir/3-ccc" 3)" 2>/dev/null)
check "backup reports failure when cp fails" "__SSHFOX_BACKUP_FAILED__" "$out"
# 攻击:仓库里提交 .sshfox/backups -> 工作区外的目录。不能往里写,更不能在里面跑清理
victim="$ROOT/victim"; mkdir -p "$victim" "$ROOT/ws2/.sshfox"
i=1; while [ $i -le 6 ]; do printf 'precious' > "$victim/file$i"; i=$((i+1)); done
ln -s "$victim" "$ROOT/ws2/.sshfox/backups"
cp "$src" "$ROOT/ws2/read.txt"
out=$(sh -c "$(backup_script "$ROOT/ws2" "$ROOT/ws2/read.txt" "$ROOT/ws2/.sshfox/backups/1-x-read.txt" 3)")
check "backup refuses symlinked backups dir" "__SSHFOX_BACKUP_SYMLINK__" "$out"
check "symlinked backups dir: victim files untouched" 6 "$(ls -1 "$victim" | wc -l | tr -d ' ')"
check "symlinked backups dir: no .gitignore planted" 0 "$([ -e "$victim/.gitignore" ] && echo 1 || echo 0)"
# .sshfox 本身是链接同样拒绝
mkdir -p "$ROOT/ws3"; ln -s "$victim" "$ROOT/ws3/.sshfox"; cp "$src" "$ROOT/ws3/read.txt"
out=$(sh -c "$(backup_script "$ROOT/ws3" "$ROOT/ws3/read.txt" "$ROOT/ws3/.sshfox/backups/1-x" 3)")
check "backup refuses symlinked .sshfox" "__SSHFOX_BACKUP_SYMLINK__" "$out"
check "symlinked .sshfox: victim untouched" 0 "$([ -e "$victim/backups" ] && echo 1 || echo 0)"

# 13. RemoteTaskStore:同步目录与列表(用隔离的 HOME,不碰真实家目录)
FAKEHOME="$ROOT/home"; mkdir -p "$FAKEHOME"
home_out=$(HOME="$FAKEHOME" sh -c 'mkdir -p -m 700 "$HOME/.sshfox/tasks" && printf "%s" "$HOME"')
check "sync ensureDirectory returns home" "$FAKEHOME" "$home_out"
perm=$(ls -ld "$FAKEHOME/.sshfox/tasks" | cut -c1-10)
check "sync dir is 700" "drwx------" "$perm"

# 目录为空时必须安静返回空,不能让通配符泄漏成字面量
out=$(HOME="$FAKEHOME" sh -c 'for f in "$HOME"/.sshfox/tasks/*.meta.json; do [ -f "$f" ] || continue; printf "\n===SSHFOX_TASK_META===\n"; cat "$f"; done 2>/dev/null | head -c 400000')
check "sync list is empty before first push" "" "$out"

printf '{"schema":1,"title":"甲"}' > "$FAKEHOME/.sshfox/tasks/a.meta.json"
printf '{"schema":1,"title":"乙"}' > "$FAKEHOME/.sshfox/tasks/b.meta.json"
printf 'FULLTRANSCRIPT' > "$FAKEHOME/.sshfox/tasks/a.json"
out=$(HOME="$FAKEHOME" sh -c 'for f in "$HOME"/.sshfox/tasks/*.meta.json; do [ -f "$f" ] || continue; printf "\n===SSHFOX_TASK_META===\n"; cat "$f"; done 2>/dev/null | head -c 400000')
n=$(printf '%s' "$out" | grep -c '===SSHFOX_TASK_META===')
check "sync list finds both metas" 2 "$n"
case "$out" in *FULLTRANSCRIPT*) check "sync list excludes full transcripts" ok "LEAKED full text into list" ;; *) check "sync list excludes full transcripts" ok ok ;; esac

# 14. 后台 Job 新形态:家目录 + 700 + 批量状态查询(完整生命周期)
JHOME="$ROOT/jobhome"; mkdir -p "$JHOME"
JID="a1b2c3d4"
export HOME_BAK="$HOME"

# 启动(与 JobTools.startBackgroundJob 同形)
HOME="$JHOME" sh -c "
mkdir -p -m 700 \"\$HOME/.sshfox/jobs/$JID\" \
 && chmod 700 \"\$HOME/.sshfox\" \"\$HOME/.sshfox/jobs\" \
 && cd '$ROOT/ws' \
 && { nohup sh -c '(
sleep 1; echo job-output # 行尾注释不能吃掉收尾
exit 3
); echo \$? > \"\$HOME/.sshfox/jobs/$JID/exit-code\"' > \"\$HOME/.sshfox/jobs/$JID/stdout.log\" 2>&1 & echo \$! > \"\$HOME/.sshfox/jobs/$JID/pid\"; }; cat \"\$HOME/.sshfox/jobs/$JID/pid\"
" > "$ROOT/jobpid.out" 2>/dev/null
pid=$(cat "$ROOT/jobpid.out" | tr -d ' \n')
case "$pid" in ''|*[!0-9]*) check "job pid captured (home)" numeric "BAD: [$pid]" ;; *) check "job pid captured (home)" ok ok ;; esac
perm=$(ls -ld "$JHOME/.sshfox/jobs/$JID" | cut -c1-10)
check "job dir is 700" "drwx------" "$perm"
perm=$(ls -ld "$JHOME/.sshfox/jobs" | cut -c1-10)
check "job parent dir is 700" "drwx------" "$perm"

# 批量状态:此刻应为 running
status_cmd='for d in "$HOME"/.sshfox/jobs/*/; do
  [ -d "$d" ] || continue
  id=$(basename "$d")
  if [ -f "$d/exit-code" ]; then
    printf "%s finished %s\n" "$id" "$(cat "$d/exit-code" 2>/dev/null | tr -d " \n")"
  else
    p=$(cat "$d/pid" 2>/dev/null)
    if [ -n "$p" ] && kill -0 "$p" 2>/dev/null; then
      st=$(ps -o stat= -p "$p" 2>/dev/null)
      case "$st" in
        Z*) printf "%s zombie -\n" "$id" ;;
        *) printf "%s running -\n" "$id" ;;
      esac
    else
      printf "%s unknown -\n" "$id"
    fi
  fi
done 2>/dev/null'
out=$(HOME="$JHOME" sh -c "$status_cmd")
check "batch status reports running" "$JID running -" "$out"

sleep 2

# 结束后:退出码必须落盘并被批量查询读到
out=$(HOME="$JHOME" sh -c "$status_cmd")
# 命令以 `exit 3` 结尾:子 shell 包裹让退出码照样落盘(不包的话这里会是 unknown)
case "$out" in "$JID finished 3") check "batch status reports finished with exit code" ok ok ;; *) check "batch status reports finished with exit code" ok "BAD: $out" ;; esac
check "job log captured" "job-output" "$(cat "$JHOME/.sshfox/jobs/$JID/stdout.log")"

# 空目录时安静返回(还没起过任何 Job)
EMPTYHOME="$ROOT/emptyhome"; mkdir -p "$EMPTYHOME/.sshfox/jobs"
out=$(HOME="$EMPTYHOME" sh -c "$status_cmd")
check "batch status empty when no jobs" "" "$out"

# 15. kill 脚本:必须杀掉整棵进程树。启动形态多包了一层 `( )`,干活的是孙进程,
# 只 `pkill -P` 杀直接子进程的话,它会被 init 收养继续跑。
KID="deadbeef"
mkdir -p -m 700 "$JHOME/.sshfox/jobs/$KID"
HOME="$JHOME" sh -c "{ nohup sh -c '(
sleep 31 && echo never
); echo \$? > /dev/null' > /dev/null 2>&1 & echo \$! > \"\$HOME/.sshfox/jobs/$KID/pid\"; }"
sleep 0.3
kpid=$(cat "$JHOME/.sshfox/jobs/$KID/pid")
HOME="$JHOME" sh -c "p=\$(cat \"\$HOME/.sshfox/jobs/$KID/pid\" 2>/dev/null); if [ -n \"\$p\" ]; then _tree() { echo \"\$1\"; for _c in \$(pgrep -P \"\$1\" 2>/dev/null); do _tree \"\$_c\"; done; }; kill -TERM \$(_tree \"\$p\") 2>/dev/null; echo 'sent'; else echo 'no pid'; fi" > /dev/null
sleep 0.5
kill -0 "$kpid" 2>/dev/null
check "kill script stops the job" 1 "$?"
ps -eo args | grep -q '^sleep 31$'
check "kill script stops the grandchild worker" 1 "$?"

# 16. RemoteProbe:一条命令采集 Job / tmux / 外部 agent(与 RemoteProbe.script 逐字一致,
#     RemoteProbeTests.testShellTestUsesExactScript 守着;改脚本两边一起改)
# 先落到文件再读:bash 3.2(macOS 的 /bin/sh)解析 `$( heredoc )` 里的 case 分支有老 bug。
mkdir -p "$ROOT/probe"
cat > "$ROOT/probe/script.sh" <<'SSHFOX_PROBE_EOF'
_sec() { printf '\n@@%s %s\n' "$M" "$*"; }
_sec jobs
for d in "$HOME"/.sshfox/jobs/*/; do
  [ -d "$d" ] || continue
  id=$(basename "$d")
  if [ -f "$d/exit-code" ]; then
    printf '%s finished %s\n' "$id" "$(cat "$d/exit-code" 2>/dev/null | tr -d ' \n')"
  else
    p=$(cat "$d/pid" 2>/dev/null)
    if [ -n "$p" ] && kill -0 "$p" 2>/dev/null; then
      st=$(ps -o stat= -p "$p" 2>/dev/null)
      case "$st" in
        Z*) printf '%s zombie -\n' "$id" ;;
        *) printf '%s running -\n' "$id" ;;
      esac
    else
      printf '%s unknown -\n' "$id"
    fi
  fi
done 2>/dev/null
if command -v tmux >/dev/null 2>&1; then
  T=$(printf '\037')
  TAB=$(printf '\t')
  _sec tmux ok
  tmux list-sessions -F "#{session_name}${TAB}#{session_windows}${TAB}#{session_attached}${TAB}#{session_activity}" 2>/dev/null
  tmux list-panes -a -F "#{pane_id}${TAB}#{window_index}.#{pane_index}${TAB}#{pane_pid}${TAB}#{session_name}${TAB}#{pane_current_command}" 2>/dev/null | head -n 200 |
  while IFS="$TAB" read -r pid idx ppid sess cmd; do
    a0=$(ps -o args= -p "$ppid" 2>/dev/null | head -n 1)
    c=$(pgrep -P "$ppid" 2>/dev/null | head -n 1)
    a1=""
    [ -n "$c" ] && a1=$(ps -o args= -p "$c" 2>/dev/null | head -n 1)
    _sec pane
    printf '%s\n' "$pid$T$sess$T$idx$T$cmd$T$a0$T$a1"
    case "$cmd $a0 $a1" in
      *claude*|*codex*|*gemini*|*aider*|*opencode*)
        tmux capture-pane -p -t "$pid" </dev/null 2>/dev/null | sed '/^[[:space:]]*$/d' | tail -n 20 ;;
    esac
  done
else
  _sec tmux absent
fi
_sec end
SSHFOX_PROBE_EOF
PROBE_SCRIPT=$(cat "$ROOT/probe/script.sh")
PROOT="$ROOT/probe"
PHOME="$PROOT/home"
mkdir -p "$PHOME/.sshfox/jobs/j1" "$PHOME/.sshfox/jobs/j2" "$PHOME/.sshfox/jobs/j3" "$PROOT/bin" "$PROOT/notmux" "$PROOT/fake"
echo 3 > "$PHOME/.sshfox/jobs/j1/exit-code"
sleep 30 & JPID=$!
echo "$JPID" > "$PHOME/.sshfox/jobs/j2/pid"
echo 999999 > "$PHOME/.sshfox/jobs/j3/pid"

probe() { # PATH
  env -u TMUX HOME="$PHOME" PATH="$1" sh -c "M=TESTMARK
$PROBE_SCRIPT" 2>&1
}
# 第 n 个段头之后、下一个段头之前的正文
nth_section() { # output n
  printf '%s\n' "$1" | awk -v want="$2" '/^@@TESTMARK /{n++; next} n==want'
}

# 16a. 没有 tmux:只给脚本用到的那几个外部工具,PATH 里刻意不放 tmux
for t in sh basename cat tr ps head pgrep sed tail; do
  ln -s "$(command -v $t)" "$PROOT/notmux/$t"
done
out=$(probe "$PROOT/notmux")
printf '%s\n' "$out" | grep -q '^@@TESTMARK end$'; check "probe(no tmux) reaches end marker" 0 "$?"
printf '%s\n' "$out" | grep -q '^@@TESTMARK tmux absent$'; check "probe(no tmux) reports absent" 0 "$?"
jobs_out=$(nth_section "$out" 1 | grep . | sort | tr '\n' ';')
check "probe jobs section" "j1 finished 3;j2 running -;j3 unknown -;" "$jobs_out"

# 16b. 假 tmux:验证逐 pane 的字段、子进程参数、抓屏的过滤与截断
printf '#!/bin/sh\nsleep 30\n' > "$PROOT/bin/claude"
chmod +x "$PROOT/bin/claude"
sh -c "'$PROOT/bin/claude'; :" & APID=$!
sleep 30 & SPID=$!
sleep 0.3
TAB=$(printf '\t')
{
  echo '#!/bin/sh'
  echo 'case "$1" in'
  # 分隔符在生成时就展开成真字符(与真 tmux 一样输出制表符)。
  echo "  list-sessions) echo 'work | api${TAB}1${TAB}0${TAB}1700000000' ;;"
  # 字段顺序与 RemoteProbe.script 的 list-panes -F 一致:id、窗口.窗格、pid、会话名、命令(可能为空,放最后)
  echo "  list-panes) echo '%1${TAB}0.0${TAB}$APID${TAB}work | api${TAB}2.0.14'; echo '%2${TAB}0.1${TAB}$SPID${TAB}work | api${TAB}' ;;"
  echo '  capture-pane) i=1; while [ $i -le 25 ]; do echo "line $i"; echo ""; echo "   "; i=$((i+1)); done; echo "Do you want to proceed?" ;;'
  echo 'esac'
} > "$PROOT/fake/tmux"
chmod +x "$PROOT/fake/tmux"
out=$(probe "$PROOT/fake:$PATH")
printf '%s\n' "$out" | grep -q '^@@TESTMARK tmux ok$'; check "probe(fake tmux) reports ok" 0 "$?"
printf '%s\n' "$out" | grep -q '^@@TESTMARK end$'; check "probe(fake tmux) reaches end marker" 0 "$?"
# 段序:1 jobs、2 tmux、3 pane(%1)、4 pane(%2)、5 end
sess=$(nth_section "$out" 2 | head -n 1 | tr '\t' '|')
check "probe session line keeps spaces and pipes" "work | api|1|0|1700000000" "$sess"
p1=$(nth_section "$out" 3)
check "probe pane id" "%1" "$(printf '%s\n' "$p1" | head -n 1 | cut -d "$(printf '\037')" -f 1)"
case "$(printf '%s\n' "$p1" | head -n 1 | cut -d "$(printf '\037')" -f 6)" in
  *claude*) check "probe pane child args reveal agent" ok ok ;;
  *) check "probe pane child args reveal agent" ok "BAD: $p1" ;;
esac
cap_lines=$(printf '%s\n' "$p1" | sed 1d | grep .)
check "probe capture is trimmed to 20 lines" 20 "$(printf '%s\n' "$cap_lines" | wc -l | tr -d ' ')"
check "probe capture drops blank lines" 0 "$(printf '%s\n' "$cap_lines" | grep -c '^[[:space:]]*$')"
check "probe capture keeps the last line" "Do you want to proceed?" "$(printf '%s\n' "$cap_lines" | tail -n 1)"
# 每个段头前都有一个换行(_sec 的 \n),所以只数非空行
check "probe plain pane has no capture" 1 "$(nth_section "$out" 4 | grep -c .)"

# 16c. 真 tmux(有就跑):核对 -F 格式串在真实 tmux 上的输出;TMUX_TMPDIR 隔离出独立的 server
if command -v tmux >/dev/null 2>&1; then
  export TMUX_TMPDIR="$PROOT/tmuxsock"; mkdir -p "$TMUX_TMPDIR"
  printf '#!/bin/sh\necho "Do you want to proceed? (y/n)"\nsleep 30\n' > "$PROOT/bin/claude"
  env -u TMUX tmux new-session -d -s 'probe test' "$PROOT/bin/claude"
  sleep 0.5
  out=$(probe "$PATH")
  sess=$(nth_section "$out" 2 | grep '^probe test' | cut -f 1,2 | tr '\t' '|')
  check "probe(real tmux) lists session" "probe test|1" "$sess"
  printf '%s\n' "$out" | grep -q 'Do you want to proceed? (y/n)'; check "probe(real tmux) captures agent screen" 0 "$?"
  env -u TMUX tmux kill-server 2>/dev/null
  unset TMUX_TMPDIR
else
  echo "SKIP: probe(real tmux) — 本机没有 tmux"
fi
kill "$JPID" "$SPID" 2>/dev/null
kill $(pgrep -P "$APID") "$APID" 2>/dev/null

echo ""
echo "=== $PASS passed, $FAIL failed ==="
rm -rf "$ROOT"
[ "$FAIL" -eq 0 ]
