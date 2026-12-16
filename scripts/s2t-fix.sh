#!/usr/bin/env bash
# s2t-fix.sh — S2T.nvim 常见故障一键修复
#
# 用法:
#   bash scripts/s2t-fix.sh --mic      重置并重新申请麦克风权限（自动探测责任终端应用）
#   bash scripts/s2t-fix.sh --sweep    清理孤儿 sox 进程与遗留 WAV
#   bash scripts/s2t-fix.sh --history  修复 history.json 中的非法 UTF-8
#   bash scripts/s2t-fix.sh --all      全部执行（默认）
#   bash scripts/s2t-fix.sh --mic --app <bundle-id>   指定终端应用 bundle id
#
# 退出码: 0=成功 / 2=需要人工处理 / 1=参数或环境错误
set -u

AUDIO_DIR="$HOME/.local/share/nvim/s2t/audio"
HIST="$HOME/.local/share/nvim/s2t/history.json"
WAV_PROBE=/tmp/s2t_fix_probe.wav
DO_MIC=0; DO_SWEEP=0; DO_HIST=0; APP_ID="${S2T_MIC_APP:-}"

for arg in "$@"; do
  case "$arg" in
    --mic) DO_MIC=1 ;;
    --sweep) DO_SWEEP=1 ;;
    --history) DO_HIST=1 ;;
    --all) DO_MIC=1; DO_SWEEP=1; DO_HIST=1 ;;
    --app) ;;  # handled below
  esac
done
while [ $# -gt 0 ]; do
  [ "$1" = "--app" ] && { APP_ID="$2"; shift 2; continue; }
  shift
done
[ $DO_MIC -eq 0 ] && [ $DO_SWEEP -eq 0 ] && [ $DO_HIST -eq 0 ] && { DO_MIC=1; DO_SWEEP=1; DO_HIST=1; }

say_step() { printf '\n\033[1m== %s ==\033[0m\n' "$*"; }
amp_of()   { sox "$1" -n stat 2>&1 | awk '/Maximum amplitude/{print $3}'; }

# 从进程树向上找第一个 .app 应用（tmux client → 宿主终端）
find_app_bundle() {
  local pid="$1" depth=0
  while [ "$pid" -gt 1 ] && [ $depth -lt 12 ]; do
    local comm; comm=$(ps -o comm= -p "$pid" 2>/dev/null) || return 1
    case "$comm" in
      *.app/Contents/MacOS/*)
        local app="${comm%%.app/*}.app"
        mdls -name kMDItemCFBundleIdentifier -raw "$app" 2>/dev/null
        return 0 ;;
    esac
    pid=$(ps -o ppid= -p "$pid" 2>/dev/null | tr -d ' ')
    [ -z "$pid" ] && return 1
    depth=$((depth+1))
  done
  return 1
}

detect_terminal_app() {
  # 1) tmux 客户端的宿主终端
  if command -v tmux >/dev/null 2>&1; then
    for cpid in $(tmux list-clients -F '#{client_pid}' 2>/dev/null); do
      local bid; bid=$(find_app_bundle "$cpid")
      [ -n "$bid" ] && { echo "$bid"; return 0; }
    done
  fi
  # 2) 自己进程树的宿主终端
  local bid; bid=$(find_app_bundle $$)
  [ -n "$bid" ] && { echo "$bid"; return 0; }
  return 1
}

# ---------- 麦克风修复 ----------
fix_mic() {
  say_step "麦克风权限修复"
  [ -z "$APP_ID" ] && APP_ID=$(detect_terminal_app)
  if [ -z "$APP_ID" ]; then
    echo "  无法自动探测终端应用，请用 --app <bundle-id> 指定"
    echo "  常见: fun.tw93.kaku(Kaku) com.googlecode.iterm2(iTerm) com.apple.Terminal"
    return 2
  fi
  echo "  责任应用: $APP_ID"

  echo "  重置 TCC 麦克风授权记录..."
  tccutil reset Microphone "$APP_ID" 2>/dev/null \
    && echo "  已重置，将重新弹授权框" \
    || echo "  重置无果（可能从未申请，继续触发）"

  echo
  echo "  >>> 即将触发麦克风访问 —— 屏幕出现「想要访问麦克风」时请点【允许】<<<"
  echo "  （若弹窗隐藏在其它桌面/通知中心被错过，也可去 系统设置→麦克风 手动打开）"
  sleep 1
  sox -q -t coreaudio default -b 16 -c 1 -r 16000 -e signed-integer -t wav "$WAV_PROBE" trim 0 3 &
  local pid=$! waited=0
  while kill -0 $pid 2>/dev/null; do
    sleep 1; waited=$((waited+1))
    if [ $waited -ge 60 ]; then
      kill -9 $pid 2>/dev/null
      echo "  等待授权超时 —— 请手动到 系统设置→隐私与安全性→麦克风 打开 $APP_ID 后重试"
      return 2
    fi
    [ $((waited % 10)) -eq 0 ] && echo "  ...等待授权/录音中 ($waited s)"
  done
  wait $pid 2>/dev/null

  local amp; amp=$(amp_of "$WAV_PROBE")
  echo "  录音振幅: ${amp:-无数据}"
  if [ -n "$amp" ] && awk "BEGIN{exit !($amp >= 0.0005)}"; then
    echo "  ✓ 麦克风已能采到真实音频"
    return 0
  fi
  echo "  ✗ 仍是静音。"
  echo "    - 系统设置→隐私与安全性→麦克风 里确认 $APP_ID 已打开，然后重跑 --mic"
  echo "    - 若 nvim 跑在 tmux 中：tmux server 必须由同一个终端应用（$APP_ID）启动。"
  echo "      若 server 是 launchd 守护进程创建的，macOS 会静默拒绝麦克风且不弹授权窗。"
  echo "      修复：保存工作后 'tmux kill-server'，再回到 $APP_ID 里重新 'tmux new -s <name>'。"
  return 2
}

# ---------- 孤儿清理 ----------
fix_sweep() {
  say_step "孤儿录音进程 / WAV 清理"
  local killed=0 removed=0 freed=0

  for p in $(pgrep -f 'sox.*coreaudio' 2>/dev/null); do
    local ppid; ppid=$(ps -o ppid= -p $p 2>/dev/null | tr -d ' ')
    if [ "$ppid" = "1" ]; then
      kill -9 $p 2>/dev/null && killed=$((killed+1))
      echo "  杀掉孤儿 sox: pid=$p"
    fi
  done
  [ $killed -eq 0 ] && echo "  无孤儿 sox 进程"

  if [ -d "$AUDIO_DIR" ]; then
    # history 引用的文件保留
    local refs; refs=$(python3 -c "
import json,os
try:
    d=json.load(open('$HIST'))
    items=d.get('items',d) if isinstance(d,dict) else d
    print('\n'.join(i.get('audio_path','') for i in items if isinstance(i,dict)))
except Exception:
    print('')
" 2>/dev/null)
    local now; now=$(date +%s)
    while IFS= read -r f; do
      [ -z "$f" ] && continue
      if printf '%s\n' "$refs" | grep -qF "$f"; then continue; fi
      # 有活跃进程持有的跳过
      if lsof -t -- "$f" >/dev/null 2>&1; then continue; fi
      local mt sz; mt=$(stat -f %m "$f" 2>/dev/null || echo 0); sz=$(stat -f %z "$f" 2>/dev/null || echo 0)
      # 2 分钟内的新文件可能是正在写入的，保守跳过
      [ $((now - mt)) -lt 120 ] && continue
      freed=$((freed + sz)); rm -f "$f"; removed=$((removed+1))
    done < <(find "$AUDIO_DIR" -name '*.wav' 2>/dev/null)
    echo "  清理遗留 WAV: $removed 个 (释放 $((freed/1024)) KB)"
  else
    echo "  audio/ 目录不存在，无需清理"
  fi
  return 0
}

# ---------- history 修复 ----------
fix_history() {
  say_step "history.json 修复"
  [ ! -f "$HIST" ] && { echo "  无 history.json，跳过"; return 0; }
  python3 - "$HIST" <<'PYEOF'
import json, sys, shutil
p = sys.argv[1]
raw = open(p,'rb').read()
try:
    raw.decode('utf-8'); json.loads(raw)
    print("  已合法，无需修复"); sys.exit(0)
except UnicodeDecodeError:
    pass
except json.JSONDecodeError as e:
    print(f"  JSON 结构损坏（非 UTF-8 问题）: {e} —— 建议人工检查，已跳过"); sys.exit(0)
shutil.copy(p, p + '.bak')
fixed = raw.decode('utf-8', errors='ignore')
d = json.loads(fixed)
open(p,'w',encoding='utf-8').write(fixed)
n = len(d.get('items', d)) if isinstance(d, dict) else len(d)
print(f"  已修复（丢弃坏字节，备份 → {p}.bak），保留 {n} 条记录")
PYEOF
  return 0
}

RC=0
[ $DO_MIC -eq 1 ] && { fix_mic || RC=$?; }
[ $DO_SWEEP -eq 1 ] && { fix_sweep || RC=$?; }
[ $DO_HIST -eq 1 ] && { fix_history || RC=$?; }

echo
if [ $RC -eq 0 ]; then
  echo "修复完成 —— 建议再跑 bash scripts/s2t-doctor.sh 确认全链路"
else
  echo "部分修复未完成（见上文提示），处理后建议重跑 s2t-doctor.sh 验证"
fi
exit $RC
