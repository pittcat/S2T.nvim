#!/usr/bin/env bash
# s2t-doctor.sh — S2T.nvim 全链路体检
#
# 按链路易出问题顺序逐段检查，第一个 FAIL 即病灶所在：
#   1  依赖可执行文件 (nvim/sox/python3/curl)
#   2  插件可被 Neovim 加载 (runtimepath / 语法)
#   3  凭证文件 (doubao.apiKey / deepseek.apiKey)
#   4  音频输入设备 (默认输入 / 音量 / 麦克风权限=TCC)
#   5  录音→WAV 链路 (sox coreaudio 实际采样)
#   6  豆包 ASR 端到端 (say 合成语音 → bridge → 转写)
#   7  DeepSeek API 连通性
#   8  history.json 数据健康
#   9  孤儿录音进程 / WAV 检查
#
# 用法: bash scripts/s2t-doctor.sh
# 退出码 = 第一个失败步骤编号；0 = 全部通过
set -u

PLUGIN_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
BRIDGE="$PLUGIN_DIR/lua/s2t/bridge/doubao_bridge.py"
CRED="$HOME/.local/share/nvim/s2t/credentials.json"
HIST="$HOME/.local/share/nvim/s2t/history.json"
AUDIO_DIR="$HOME/.local/share/nvim/s2t/audio"
DOUBAO_URL="${S2T_DOUBAO_URL:-https://openspeech.bytedance.com/api/v3/auc/bigmodel/submit}"
DOUBAO_RES="${S2T_DOUBAO_RES:-volc.seedasr.auc}"
NVIM_INIT="${S2T_NVIM_INIT:-$HOME/.space-vim/init.vim}"
[ -f "$NVIM_INIT" ] || NVIM_INIT="$HOME/.config/nvim/init.vim"

STEP=0; FAILS=0; FIRST_FAIL=""
TMPD="$(mktemp -d /tmp/s2t-doctor.XXXXXX)"
trap 'rm -rf "$TMPD"' EXIT

pass() { printf '  \033[32m✓\033[0m %s\n' "$*"; }
fail() { printf '  \033[31m✗\033[0m %s\n' "$*"; FAILS=$((FAILS+1)); [ -z "$FIRST_FAIL" ] && FIRST_FAIL="步骤$STEP"; }
warn() { printf '  \033[33m⚠\033[0m %s\n' "$*"; }
info() { printf '    %s\n' "$*"; }
step() { STEP=$((STEP+1)); printf '\n\033[1m[%d] %s\033[0m\n' "$STEP" "$*"; }

# 限时录音：sox 被 TCC 弹窗挂起时不会自己退出，需要后台+看门狗杀掉
# 用法: record_wav <path> <seconds> <watchdog_seconds>
record_wav() {
  local out="$1" secs="$2" wd="$3"
  sox -q -t coreaudio default -b 16 -c 1 -r 16000 -e signed-integer -t wav "$out" trim 0 "$secs" &
  local pid=$! waited=0
  while kill -0 $pid 2>/dev/null; do
    sleep 0.2; waited=$((waited+1))
    if [ $((waited)) -gt $((wd*5)) ]; then
      kill -9 $pid 2>/dev/null; wait $pid 2>/dev/null
      return 2   # 超时：疑似权限弹窗挂起
    fi
  done
  wait $pid 2>/dev/null
  return 0
}
amp_of() { sox "$1" -n stat 2>&1 | awk '/Maximum amplitude/{print $3}'; }

# ---------- 1. 依赖 ----------
step "依赖可执行文件"
ok=1
for c in nvim sox python3 curl; do
  if command -v "$c" >/dev/null 2>&1; then
    pass "$c -> $(command -v $c)"
  else
    fail "$c 未找到"; ok=0
  fi
done
if command -v nvim >/dev/null 2>&1; then
  v=$(nvim --version | head -1 | sed 's/[^0-9]*\([0-9.]*\).*/\1/')
  vmin=$(echo "$v" | cut -d. -f2)
  if [ "${vmin:-0}" -lt 10 ] 2>/dev/null; then
    warn "Neovim $v < 0.10，建议升级"
  else
    pass "Neovim $v"
  fi
fi
[ $ok -eq 0 ] && { info "基础依赖缺失，后续检查无意义"; echo; echo "首个失败点: $FIRST_FAIL"; exit $STEP; }

# ---------- 2. 插件加载 ----------
step "插件可被 Neovim 加载"
if [ -f "$NVIM_INIT" ]; then
  R=$(timeout 60 nvim --headless -u "$NVIM_INIT" \
        "+lua print('S2T_LOADED', pcall(require,'s2t'))" +q 2>&1 | grep S2T_LOADED | tail -1)
  case "$R" in
    *true*)  pass "require('s2t') ok (init: $NVIM_INIT)" ;;
    *false*) fail "require('s2t') 报错: $R" ;;
    *)       warn "无法判定（输出: ${R:-<empty>}）——可能 init.vim 不加载 s2t" ;;
  esac
else
  warn "未找到 init.vim，跳过插件加载检查 (设 S2T_NVIM_INIT 指定)"
fi
[ -f "$BRIDGE" ] && pass "bridge 脚本存在" || fail "bridge 脚本缺失: $BRIDGE"
python3 -m py_compile "$BRIDGE" 2>/dev/null && pass "bridge 语法正常" || fail "bridge 语法错误"

# ---------- 3. 凭证 ----------
step "凭证文件"
if [ -f "$CRED" ]; then
  R=$(python3 - "$CRED" <<'PYEOF'
import json, sys
try:
    d = json.load(open(sys.argv[1]))
except Exception as e:
    print("PARSE_FAIL"); sys.exit(0)
dk = (d.get('doubao') or {}).get('apiKey') or (d.get('doubao') or {}).get('api_key')
sk = (d.get('deepseek') or {}).get('apiKey') or (d.get('deepseek') or {}).get('api_key')
print(("DOUBAO ok " if dk else "DOUBAO missing ") + ("DEEPSEEK ok" if sk else "DEEPSEEK missing"))
PYEOF
)
  case "$R" in
    *PARSE_FAIL*) fail "credentials.json 不是合法 JSON" ;;
    *"DOUBAO missing"*) fail "doubao.apiKey 缺失 → :S2TConfig 或编辑 $CRED" ;;
    *"DOUBAO ok"*) pass "doubao.apiKey 已配置" ;;
  esac
  case "$R" in
    *"DEEPSEEK missing"*) warn "deepseek.apiKey 缺失（polish 不可用，转写不受影响）" ;;
    *"DEEPSEEK ok"*) pass "deepseek.apiKey 已配置" ;;
  esac
else
  fail "credentials.json 不存在: $CRED"
fi

# ---------- 4. 输入设备 ----------
step "音频输入设备"
IN_DEV=$(system_profiler SPAudioDataType 2>/dev/null | awk '/Default Input Device: Yes/{print last} {if ($0 ~ /^[[:space:]]+[A-Za-z0-9].*:[[:space:]]*$/) last=$0}' | sed 's/^ *//;s/:[[:space:]]*$//')
IN_VOL=$(osascript -e 'input volume of (get volume settings)' 2>/dev/null || echo "?")
info "默认输入设备: ${IN_DEV:-未知} | 输入音量: ${IN_VOL:-?}"
[ "$IN_VOL" = "0" ] && warn "输入音量为 0（系统设置→声音→输入 调高）"

# ---------- 5. 录音采样 ----------
step "录音采样 (sox coreaudio → WAV)"
record_wav "$TMPD/probe.wav" 2 8
RC=$?
if [ $RC -eq 2 ]; then
  fail "录音进程超时挂起 → TCC 授权弹窗正等待你点击（看其他桌面/通知中心），或权限被拒。"
  info "修复: bash scripts/s2t-fix.sh --mic"
else
  AMP=$(amp_of "$TMPD/probe.wav")
  info "采样振幅: ${AMP:-无数据}"
  if [ -z "$AMP" ]; then
    fail "未产出 WAV 文件"
  elif awk "BEGIN{exit !($AMP < 0.0005)}"; then
    fail "纯静音 (amp≈$AMP) → 麦克风被 macOS 拒绝（TCC 拒绝时不报错，只喂全零音频）"
    info "常见原因:"
    info "  1) 终端应用未获麦克风授权 → 系统设置→隐私与安全性→麦克风 打开对应终端"
    info "  2) nvim 跑在 tmux 里，且 tmux server 由 launchd 守护进程创建（如 tmux-mcp-server）"
    info "     → 请求的责任进程是 launchd，macOS 会静默拒绝且不弹授权窗"
    info "     → 需从 Ghostty/Terminal 里重建 tmux server（tmux kill-server 后重新 new）"
    info "修复: bash scripts/s2t-fix.sh --mic"
  elif awk "BEGIN{exit !($AMP < 0.002)}"; then
    warn "有信号但很弱 (amp=$AMP)，若转写仍报 no valid speech 请检查默认输入设备是否对准你说话"
  else
    pass "麦克风有真实采样 (amp=$AMP)"
  fi
fi

# ---------- 6. 豆包 ASR 端到端 ----------
step "豆包 ASR 端到端 (合成语音→bridge→转写)"
API_KEY=$(python3 -c "import json;d=json.load(open('$CRED'));print((d.get('doubao')or{}).get('apiKey')or(d.get('doubao')or{}).get('api_key')or'')" 2>/dev/null)
if [ -z "$API_KEY" ]; then
  fail "无 apiKey，跳过"
else
  say -o "$TMPD/speech.aiff" "你好，这是 S2T 体检合成语音测试" 2>/dev/null
  sox "$TMPD/speech.aiff" -r 16000 -c 1 -b 16 "$TMPD/speech.wav" 2>/dev/null
  OUT=$(python3 "$BRIDGE" --url "$DOUBAO_URL" --resource-id "$DOUBAO_RES" \
        --api-key "$API_KEY" --request-id "doctor-$(date +%s)" \
        --wav "$TMPD/speech.wav" --segment-ms 200 --language auto 2>&1 | tail -1)
  case "$OUT" in
    *'"type": "final"'*) pass "转写成功: $(echo "$OUT" | python3 -c 'import json,sys;print(json.loads(sys.stdin.read())["text"])' 2>/dev/null || echo ok)" ;;
    *"no valid speech"*) fail "ASR 可达但判定无语音（合成 wav 异常?）" ;;
    *"401"*|*"403"*|*"uth"*) fail "鉴权失败 → apiKey 失效，去火山引擎控制台换 key" ;;
    *"Could not resolve"*|*"timed out"*|*"Failed to connect"*) fail "网络不通 → 检查代理/网络" ;;
    *) warn "未识别结果: $OUT" ;;
  esac
fi

# ---------- 7. DeepSeek ----------
step "DeepSeek API"
DKEY=$(python3 -c "import json;d=json.load(open('$CRED'));print((d.get('deepseek')or{}).get('apiKey')or'')" 2>/dev/null)
DMODEL=$(python3 -c "import json;d=json.load(open('$CRED'));print((d.get('deepseek')or{}).get('model')or'deepseek-v4-pro')" 2>/dev/null)
if [ -z "$DKEY" ]; then
  warn "未配置，跳过"
else
  HTTP=$(curl -sS -o "$TMPD/ds.json" -w '%{http_code}' -X POST "https://api.deepseek.com/chat/completions" \
    -H "Content-Type: application/json" -H "Authorization: Bearer $DKEY" --max-time 30 \
    -d "{\"model\":\"$DMODEL\",\"messages\":[{\"role\":\"user\",\"content\":\"hi\"}],\"max_tokens\":16,\"thinking\":{\"type\":\"disabled\"}}" 2>/dev/null)
  if [ "$HTTP" = "200" ]; then
    pass "API 正常 ($DMODEL)"
  else
    fail "HTTP $HTTP: $(head -c 160 "$TMPD/ds.json")"
  fi
fi

# ---------- 8. history.json ----------
step "history.json 数据健康"
if [ -f "$HIST" ]; then
  python3 - "$HIST" <<'PYEOF' > "$TMPD/hist.out" 2>&1
import json, sys
try:
    raw = open(sys.argv[1],'rb').read()
    raw.decode('utf-8')
except UnicodeDecodeError as e:
    print("BAD_UTF8", e.start); sys.exit(0)
try:
    d = json.loads(raw)
    print("OK", len(d.get('items', d)) if isinstance(d, dict) else len(d))
except Exception as e:
    print("BAD_JSON", e)
PYEOF
  R=$(cat "$TMPD/hist.out")
  case "$R" in
    OK*)        pass "合法 JSON，$(echo $R | awk '{print $2}') 条记录" ;;
    BAD_UTF8*)  warn "存在非法 UTF-8（字节截断的 title）→ 修复: bash scripts/s2t-fix.sh --history" ;;
    BAD_JSON*)  fail "JSON 损坏: $R" ;;
  esac
else
  info "无 history.json（未用过转写）"
fi

# ---------- 9. 孤儿检查 ----------
step "孤儿录音进程 / WAV"
ORPHAN=0
for p in $(pgrep -f 'sox.*coreaudio' 2>/dev/null); do
  ppid=$(ps -o ppid= -p $p 2>/dev/null | tr -d ' ')
  [ "$ppid" = "1" ] && { warn "孤儿 sox 进程: pid=$p"; ORPHAN=$((ORPHAN+1)); }
done
if [ -d "$AUDIO_DIR" ]; then
  stale=$(find "$AUDIO_DIR" -name '*.wav' -mmin +3 2>/dev/null | wc -l | tr -d ' ')
  [ "$stale" -gt 0 ] && warn "audio/ 有 $stale 个疑似遗留 WAV" || pass "audio/ 干净"
fi
[ $ORPHAN -eq 0 ] && pass "无孤儿 sox 进程"

# ---------- 汇总 ----------
echo
echo "================================"
if [ $FAILS -eq 0 ]; then
  echo "体检通过：未发现阻断性问题"
else
  echo "发现 $FAILS 个失败项，首个失败点: $FIRST_FAIL"
fi
exit $FAILS
