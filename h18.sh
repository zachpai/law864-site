#!/usr/bin/env bash
# =============================================================================
# h18.sh — Hermes Kimi 模型代號修復：找出 legacy Moonshot 鑰真正可用的
# 聊天模型、切換 config 預設模型、重啟 gateway、以結束碼嚴格驗證。
#
# 背景：h17 已定案根因——用 .env 的 KIMI_API_KEY（legacy Moonshot 鑰）
# 對 https://api.moonshot.ai/v1/chat/completions 打 model=kimi-for-coding，
# 無 tools／帶 tools 兩發皆 HTTP 404：
#   {"error":{"message":"Not found the model kimi-for-coding or
#     Permission denied","type":"resource_not_found_error"}}
# 即 kimi-for-coding 是 Kimi Code 端點的代號，在 Moonshot 平台端點對
# 這把鑰不可用。另：h15 的 CLI_TEST=PASS 是誤判（hermes chat -q 結束
# 碼其實為 1，腳本因 prompt 回顯含「OK」字樣誤判）——本支 CLI 驗證
# 改以結束碼為準，並印出完整輸出供判讀。
#
# 本支做四件事：
#   1. GET /v1/models 列出這把鑰可用的全部 model id。
#   2. 候選模型逐一最小實測，第一個回 200 者為 WINNER。
#   3. WINNER != kimi-for-coding 時：備份 config.yaml，只改頂層
#      model: 區塊的 default: 值（provider 不動、最小修改）。
#   4. gateway restart 後跑 hermes chat -q，以結束碼判定 PASS/FAIL。
# 金鑰值絕不印出；輸出保持短，H18 SUMMARY（<=12 行）置於最末。
# 執行方式（root shell，兩行短版）：
#   curl -O https://pailaw.tw/h18.sh
#   bash h18.sh
# =============================================================================

# 注意：不用 set -e；任何一步失敗都照實印出、繼續下一步。

HERMES_USER="hermes"
HERMES_HOME="/home/hermes"
NATIVE_DIR="${HERMES_HOME}/.hermes"
ENVFILE="${NATIVE_DIR}/.env"
CONFIG="${NATIVE_DIR}/config.yaml"
MODELS_URL="https://api.moonshot.ai/v1/models"
CHAT_URL="https://api.moonshot.ai/v1/chat/completions"

MODELS_COUNT="0"
WINNER="NONE"
CONFIG_DEFAULT="unchanged"
GATEWAY_ST="NA"
CLI_EXIT="NA"
CLI_TEST="FAIL"

note() { echo "$1"; }
fail() { echo "FAIL: $1" >&2; exit 1; }

# 以 hermes 帳號執行指令的 helper（沿用 h7／h12／h15／h16／h17 已驗證寫法）。
as_hermes() {
  local uid
  uid="$(id -u "${HERMES_USER}")"
  runuser -u "${HERMES_USER}" -- env \
    HOME="${HERMES_HOME}" \
    XDG_RUNTIME_DIR="/run/user/${uid}" \
    DBUS_SESSION_BUS_ADDRESS="unix:path=/run/user/${uid}/bus" \
    bash -lc "$1"
}

[ "$(id -u)" -eq 0 ] || fail "Run as root (current: $(whoami))."
id "${HERMES_USER}" >/dev/null 2>&1 || fail "User ${HERMES_USER} does not exist."
[ -d "${NATIVE_DIR}" ] || fail "${NATIVE_DIR} not found; native Hermes not installed."
command -v python3 >/dev/null 2>&1 || fail "python3 missing."

# --- STEP 1+2：模型清單 + 候選實測（同一段 python；金鑰不印出） -------------------
note "==> [STEP 1] GET /v1/models (ids only, key never printed)"
note "==> [STEP 2] Candidate chat tests (first HTTP 200 wins)"
PY_OUT="$(python3 - "${ENVFILE}" "${MODELS_URL}" "${CHAT_URL}" <<'PYEOF'
import json, sys, urllib.request, urllib.error

envfile, models_url, chat_url = sys.argv[1], sys.argv[2], sys.argv[3]

def clean(v):
    v = v.strip().strip('\r')
    if len(v) >= 2 and v[0] == v[-1] and v[0] in ('"', "'"):
        v = v[1:-1]
    return v.strip()

key = None
try:
    with open(envfile, encoding='utf-8', errors='replace') as f:
        for line in f:
            s = line.strip()
            if s.startswith('export '):
                s = s[len('export '):].lstrip()
            if s.startswith('KIMI_API_KEY') and '=' in s:
                key = clean(s.split('=', 1)[1])
                break
except Exception:
    key = None

if not key:
    print('NOKEY=1')
    sys.exit(0)

def http_req(url, payload=None):
    data = None
    method = 'GET'
    if payload is not None:
        data = json.dumps(payload).encode('utf-8')
        method = 'POST'
    req = urllib.request.Request(url, data=data, method=method)
    req.add_header('Authorization', 'Bearer ' + key)
    if data is not None:
        req.add_header('Content-Type', 'application/json')
    try:
        with urllib.request.urlopen(req, timeout=60) as resp:
            return resp.status, resp.read().decode('utf-8', 'replace')
    except urllib.error.HTTPError as e:
        try:
            body = e.read().decode('utf-8', 'replace')
        except Exception:
            body = ''
        return e.code, body
    except Exception as e:
        return 'ERR', str(e)

code, body = http_req(models_url)
ids = []
if code == 200:
    try:
        data = json.loads(body)
        for item in data.get('data', []):
            mid = item.get('id')
            if mid:
                ids.append(str(mid))
    except Exception:
        ids = []
print('MODELS_HTTP=%s' % code)
print('MODELS_COUNT=%d' % len(ids))
for mid in ids[:30]:
    print('MODEL_ID=%s' % mid)

FIXED = ['kimi-k2.5', 'kimi-k2-0905-preview', 'kimi-k2-turbo-preview',
         'kimi-k2.5-preview', 'moonshot-v1-8k', 'moonshot-v1-32k']
if ids:
    cands = [c for c in FIXED if c in ids]
else:
    cands = FIXED
print('CANDIDATES=%s' % (','.join(cands) if cands else 'none'))

winner = None
for c in cands:
    payload = {
        "model": c,
        "messages": [{"role": "user", "content": "嗨，你好"}],
        "max_tokens": 64,
    }
    ccode, _cbody = http_req(chat_url, payload)
    print('TRY %s HTTP=%s' % (c, ccode))
    if ccode == 200:
        winner = c
        break
print('WINNER=%s' % (winner if winner else 'NONE'))
PYEOF
)"
printf '%s\n' "${PY_OUT}"
MODELS_COUNT="$(printf '%s\n' "${PY_OUT}" | grep '^MODELS_COUNT=' | tail -n 1 | cut -d= -f2)"
WINNER="$(printf '%s\n' "${PY_OUT}" | grep '^WINNER=' | tail -n 1 | cut -d= -f2)"
[ -n "${MODELS_COUNT}" ] || MODELS_COUNT="0"
[ -n "${WINNER}" ] || WINNER="NONE"
if printf '%s\n' "${PY_OUT}" | grep -q '^NOKEY=1'; then
  note "KIMI_API_KEY not found in .env; cannot proceed."
fi

# --- STEP 3：切換 config 預設模型（最小修改） ---------------------------------------
DO_RESTART=0
if [ "${WINNER}" = "NONE" ]; then
  note "==> [STEP 3] NOCHANGE (no working candidate model)"
elif [ "${WINNER}" = "kimi-for-coding" ]; then
  note "==> [STEP 3] NOCHANGE (winner is already kimi-for-coding)"
  CONFIG_DEFAULT="kimi-for-coding"
else
  note "==> [STEP 3] Switch config model.default -> ${WINNER}"
  if [ ! -f "${CONFIG}" ]; then
    note "config.yaml NOT FOUND; NOCHANGE."
  else
    TS="$(date +%Y%m%d-%H%M%S)"
    cp -a "${CONFIG}" "${CONFIG}.bak-h18-${TS}" \
      && note "backup: config.yaml.bak-h18-${TS}" \
      || note "backup FAILED; continuing with caution."
    TMP_CFG="$(mktemp)"
    CFG_RES="$(python3 - "${CONFIG}" "${TMP_CFG}" "${WINNER}" <<'PYEOF'
import re, sys

src, dst, winner = sys.argv[1], sys.argv[2], sys.argv[3]
with open(src, encoding='utf-8', errors='replace') as f:
    lines = f.read().split('\n')

hdr = None
for i, ln in enumerate(lines):
    if re.match(r'^model\s*:\s*(#.*)?$', ln):
        hdr = i
        break
if hdr is None:
    print('NOBLOCK')
    sys.exit(0)

end = len(lines)
for j in range(hdr + 1, len(lines)):
    ln = lines[j]
    if ln.strip() and not ln[0] in (' ', '\t', '#'):
        end = j
        break

did = None
for j in range(hdr + 1, end):
    m = re.match(r'^(\s+)default\s*:.*$', lines[j])
    if m:
        lines[j] = '%sdefault: %s' % (m.group(1), winner)
        did = 'replaced'
        break
if did is None:
    # 在 provider: 行之後插入；找不到 provider 就插在 model: 下一行。
    ins = hdr + 1
    indent = '  '
    for j in range(hdr + 1, end):
        m = re.match(r'^(\s+)provider\s*:', lines[j])
        if m:
            ins = j + 1
            indent = m.group(1)
            break
    lines.insert(ins, '%sdefault: %s' % (indent, winner))
    did = 'inserted'

with open(dst, 'w', encoding='utf-8') as f:
    f.write('\n'.join(lines))
print('CHANGED=%s' % did)
PYEOF
)"
    PY_RC=$?
    note "config edit: ${CFG_RES}"
    if [ ${PY_RC} -eq 0 ] && printf '%s' "${CFG_RES}" | grep -q '^CHANGED='; then
      # 保 inode/owner：cat 回原檔而非 mv。
      cat "${TMP_CFG}" > "${CONFIG}" && note "config.yaml updated in place."
      CONFIG_DEFAULT="${WINNER}"
      DO_RESTART=1
    else
      note "config edit FAILED; NOCHANGE."
    fi
    rm -f "${TMP_CFG}"
  fi
fi

# --- STEP 4：重啟 gateway + CLI 嚴格驗證（結束碼為準） -------------------------------
if [ "${DO_RESTART}" -eq 1 ]; then
  note "==> [STEP 4] hermes gateway restart"
  if as_hermes 'export PATH="$HOME/.local/bin:$PATH"; hermes gateway restart' >/dev/null 2>&1; then
    note "gateway restart: ok"
  else
    note "gateway restart failed; trying stop + start."
    as_hermes 'export PATH="$HOME/.local/bin:$PATH"; hermes gateway stop' >/dev/null 2>&1 || true
    sleep 2
    as_hermes 'export PATH="$HOME/.local/bin:$PATH"; hermes gateway start' >/dev/null 2>&1 \
      && note "gateway start: ok" || note "gateway start FAILED."
  fi
  sleep 5
  GST="$(as_hermes 'export PATH="$HOME/.local/bin:$PATH"; hermes gateway status' 2>/dev/null | head -n 3)"
  printf '%s\n' "${GST}"
  if printf '%s' "${GST}" | grep -qi 'running'; then
    GATEWAY_ST="running"
  else
    GATEWAY_ST="unknown"
  fi

  note "==> [STEP 4b] CLI verify: hermes chat -q (exit code rules)"
  CLI_OUT="$(as_hermes 'export PATH="$HOME/.local/bin:$PATH"; timeout 120 hermes chat -q "Reply with OK only" 2>&1; echo "INNER_RC=$?"' 2>/dev/null)"
  CLI_EXIT="$(printf '%s\n' "${CLI_OUT}" | grep '^INNER_RC=' | tail -n 1 | cut -d= -f2)"
  [ -n "${CLI_EXIT}" ] || CLI_EXIT="NA"
  note "--- hermes chat output (last 15 lines) ---"
  printf '%s\n' "${CLI_OUT}" | grep -v '^INNER_RC=' | tail -n 15
  note "--- end output ---"
  if [ "${CLI_EXIT}" = "0" ]; then
    CLI_TEST="PASS"
  else
    CLI_TEST="FAIL"
  fi
else
  note "==> [STEP 4] skipped (NOCHANGE)"
fi

# --- H18 SUMMARY（<=12 行，置於最末） -------------------------------------------------
echo "=============== H18 SUMMARY ==============="
echo "MODELS: ${MODELS_COUNT}"
echo "WINNER: ${WINNER}"
echo "CONFIG DEFAULT: ${CONFIG_DEFAULT}"
echo "GATEWAY: ${GATEWAY_ST}"
echo "CLI_EXIT: ${CLI_EXIT}"
echo "CLI_TEST: ${CLI_TEST}"
echo "H18 DONE"
