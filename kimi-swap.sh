#!/usr/bin/env bash
# =============================================================================
# kimi-swap.sh — Hermes 換裝 Kimi Code 正規鑰（最後一支，一次到位）
#
# 背景：舊 .env 裡是 Moonshot 開放平台鑰（legacy sk-），打 Kimi Code
# 模型 kimi-for-coding 回 404「Not found the model ... or Permission
# denied」，gateway 因此每回合 Provider error。根因是鑰與端點不同
# 體系。使用者已訂閱 Kimi Code Plus 並取得 sk-kimi- 正規鑰（已另經
# Muse 連接器實測 HTTP 200 驗證有效），本支把 VPS 上的鑰換掉。
#
# 流程：
#   1. 互動貼鑰（read -s 不回顯）；只印 KEY_TYPE 與長度，鑰值絕不
#      進任何輸出或日誌。
#   2. 用貼上的鑰直打 api.kimi.com/coding 實測；非 200 印回應並
#      中止（不換鑰、不重啟）。
#   3. 備份 .env 後換入新鑰（tmp + cat-back 保 inode/owner）；
#      .env 若有 KIMI_BASE_URL 行一律註解停用，避免蓋掉鑰型自動
#      判定端點。
#   4. gateway restart（失敗走 stop + start fallback），等 5 秒。
#   5. hermes chat -q 嚴格驗證：PASS 只認結束碼 0（h15 曾因字串
#      比對 prompt 回顯的 OK 誤判，本支不重蹈）。
# 輸出保持短，SUMMARY（<=10 行）置於最末（noVNC 不能上捲）。
# 執行方式（root shell，兩行短版）：
#   curl -O https://pailaw.tw/kimi-swap.sh
#   bash kimi-swap.sh
# =============================================================================

# 注意：不用 set -e；任何一步失敗都照實印出。

HERMES_USER="hermes"
HERMES_HOME="/home/hermes"
NATIVE_DIR="${HERMES_HOME}/.hermes"
ENVFILE="${NATIVE_DIR}/.env"
CHAT_URL="https://api.kimi.com/coding/v1/chat/completions"

KEY_TYPE="NA"
DIRECT_HTTP="NA"
ENV_BASE_URL="NA"
GATEWAY="NA"
CLI_EXIT="NA"
CLI_TEST="NA"
RESULT="FAIL"

note() { echo "$1"; }

as_hermes() {
  local uid
  uid="$(id -u "${HERMES_USER}")"
  runuser -u "${HERMES_USER}" -- env \
    HOME="${HERMES_HOME}" \
    XDG_RUNTIME_DIR="/run/user/${uid}" \
    DBUS_SESSION_BUS_ADDRESS="unix:path=/run/user/${uid}/bus" \
    bash -lc "$1"
}

summary() {
  echo "=============== KIMI-SWAP SUMMARY ==============="
  echo "KEY_TYPE: ${KEY_TYPE}"
  echo "DIRECT_HTTP: ${DIRECT_HTTP}"
  echo "ENV_BASE_URL: ${ENV_BASE_URL}"
  echo "GATEWAY: ${GATEWAY}"
  echo "CLI_EXIT: ${CLI_EXIT}"
  echo "CLI_TEST: ${CLI_TEST}"
  echo "DONE: ${RESULT}"
}

[ "$(id -u)" -eq 0 ] || { echo "FAIL: run as root (current: $(whoami))" >&2; exit 1; }
id "${HERMES_USER}" >/dev/null 2>&1 || { echo "FAIL: user ${HERMES_USER} does not exist" >&2; exit 1; }
[ -f "${ENVFILE}" ] || { echo "FAIL: ${ENVFILE} not found" >&2; exit 1; }

# --- STEP 1：互動讀鑰（不回顯） ------------------------------------------------------
note "==> [STEP 1] Paste the new Kimi Code key (input hidden)"
printf 'Paste new Kimi Code key, then press Enter: '
read -r -s NEWKEY
echo
NEWKEY="$(printf '%s' "${NEWKEY}" | tr -d '\r' | sed -e 's/^[[:space:]]*//' -e 's/[[:space:]]*$//')"
KEY_LEN=${#NEWKEY}
case "${NEWKEY}" in
  sk-kimi-*) KEY_TYPE="sk-kimi" ;;
  *) KEY_TYPE="other" ;;
esac
note "KEY_TYPE=${KEY_TYPE} KEY_LEN=${KEY_LEN}"
if [ "${KEY_LEN}" -eq 0 ]; then
  note "FAIL: empty key; nothing changed."
  CLI_TEST="SKIPPED"
  summary
  unset NEWKEY
  exit 1
fi

# --- STEP 2：直打實測（非 200 中止） ---------------------------------------------------
note "==> [STEP 2] Direct test against api.kimi.com/coding (model kimi-for-coding)"
DIRECT_OUT="$(KIMISWAP_KEY="${NEWKEY}" python3 - "${CHAT_URL}" <<'PYEOF'
import json, os, sys, urllib.request, urllib.error

url = sys.argv[1]
key = os.environ.get("KIMISWAP_KEY", "")
payload = {
    "model": "kimi-for-coding",
    "messages": [{"role": "user", "content": "嗨，你好"}],
    "max_tokens": 32,
}
req = urllib.request.Request(url, data=json.dumps(payload).encode("utf-8"), method="POST")
req.add_header("Authorization", "Bearer " + key)
req.add_header("Content-Type", "application/json")
try:
    with urllib.request.urlopen(req, timeout=60) as resp:
        body = resp.read().decode("utf-8", "replace")
        code = resp.status
except urllib.error.HTTPError as e:
    try:
        body = e.read().decode("utf-8", "replace")
    except Exception:
        body = ""
    code = e.code
except Exception as e:
    print("DIRECT_HTTP=ERR")
    print("DIRECT_ERR=%s: %s" % (type(e).__name__, str(e)[:200]))
    sys.exit(0)
print("DIRECT_HTTP=%s" % code)
if code != 200:
    print("DIRECT_BODY=%s" % " ".join(body.split())[:300])
PYEOF
)"
printf '%s\n' "${DIRECT_OUT}"
DIRECT_HTTP="$(printf '%s\n' "${DIRECT_OUT}" | grep '^DIRECT_HTTP=' | tail -n 1 | cut -d= -f2)"
[ -n "${DIRECT_HTTP}" ] || DIRECT_HTTP="ERR"
if [ "${DIRECT_HTTP}" != "200" ]; then
  note "FAIL: direct test not 200; key NOT swapped, gateway NOT restarted."
  CLI_TEST="SKIPPED"
  summary
  unset NEWKEY
  exit 1
fi

# --- STEP 3：備份 + 換鑰 + 停用 KIMI_BASE_URL -------------------------------------------
note "==> [STEP 3] Backup .env and swap key"
TS="$(date +%Y%m%d-%H%M%S)"
cp -a "${ENVFILE}" "${ENVFILE}.bak-kimiswap-${TS}" \
  && note "backup: ${ENVFILE}.bak-kimiswap-${TS}" \
  || { note "FAIL: backup failed; nothing changed."; summary; unset NEWKEY; exit 1; }

REWRITE_OUT="$(KIMISWAP_KEY="${NEWKEY}" python3 - "${ENVFILE}" <<'PYEOF'
import os, re, sys

path = sys.argv[1]
key = os.environ.get("KIMISWAP_KEY", "")
with open(path, encoding="utf-8", errors="replace") as f:
    lines = f.read().splitlines()

out = []
key_done = False
base_state = "absent"
for ln in lines:
    s = ln.strip()
    if re.match(r"^(export\s+)?KIMI_API_KEY\s*=", s):
        if not key_done:
            out.append("KIMI_API_KEY=" + key)
            key_done = True
        continue
    if re.match(r"^(export\s+)?KIMI_BASE_URL\s*=", s):
        out.append("# kimiswap-disabled: " + ln)
        base_state = "disabled"
        continue
    if re.match(r"^#\s*(export\s+)?KIMI_BASE_URL\s*=", s) and base_state == "absent":
        base_state = "already-disabled"
    out.append(ln)
if not key_done:
    out.append("KIMI_API_KEY=" + key)

tmp = path + ".kimiswap-tmp"
with open(tmp, "w", encoding="utf-8") as f:
    f.write("\n".join(out) + "\n")
print("BASE_URL_STATE=" + base_state)
print("TMP=" + tmp)
PYEOF
)"
printf '%s\n' "${REWRITE_OUT}"
ENV_BASE_URL="$(printf '%s\n' "${REWRITE_OUT}" | grep '^BASE_URL_STATE=' | tail -n 1 | cut -d= -f2)"
TMP_ENV="$(printf '%s\n' "${REWRITE_OUT}" | grep '^TMP=' | tail -n 1 | cut -d= -f2)"
[ -n "${ENV_BASE_URL}" ] || ENV_BASE_URL="unknown"
if [ -n "${TMP_ENV}" ] && [ -f "${TMP_ENV}" ]; then
  cat "${TMP_ENV}" > "${ENVFILE}" && note "key swapped into .env (inode preserved)." \
    || note "FAIL: write to .env failed; restore from backup."
  rm -f "${TMP_ENV}"
else
  note "FAIL: rewrite failed; .env untouched."
  summary
  unset NEWKEY
  exit 1
fi
chown "${HERMES_USER}:${HERMES_USER}" "${ENVFILE}" 2>/dev/null || true
unset NEWKEY

# --- STEP 4：gateway restart ------------------------------------------------------------
note "==> [STEP 4] hermes gateway restart"
if as_hermes 'export PATH="$HOME/.local/bin:$PATH"; hermes gateway restart' >/dev/null 2>&1; then
  note "gateway restart: ok"
else
  note "gateway restart failed; trying stop + start."
  as_hermes 'export PATH="$HOME/.local/bin:$PATH"; hermes gateway stop' >/dev/null 2>&1 || true
  sleep 3
  as_hermes 'export PATH="$HOME/.local/bin:$PATH"; hermes gateway start' >/dev/null 2>&1 \
    && note "gateway start: ok" || note "gateway start FAILED."
fi
sleep 5
GW_OUT="$(as_hermes 'export PATH="$HOME/.local/bin:$PATH"; hermes gateway status' 2>&1)" || true
if printf '%s' "${GW_OUT}" | grep -qi 'running'; then
  GATEWAY="running"
else
  GATEWAY="not-running"
fi
note "GATEWAY=${GATEWAY}"

# --- STEP 5：CLI 嚴格驗證（只認結束碼 0） --------------------------------------------------
note "==> [STEP 5] CLI verify: hermes chat -q \"Reply with OK only\" (exit code rules)"
CLI_OUT="$(as_hermes 'export PATH="$HOME/.local/bin:$PATH"; timeout 120 hermes chat -q "Reply with OK only" </dev/null 2>&1; echo "INNER_RC=$?"' 2>/dev/null)"
CLI_EXIT="$(printf '%s\n' "${CLI_OUT}" | grep '^INNER_RC=' | tail -n 1 | cut -d= -f2)"
[ -n "${CLI_EXIT}" ] || CLI_EXIT="NA"
echo "--- chat output (last 10 lines) ---"
printf '%s\n' "${CLI_OUT}" | grep -v '^INNER_RC=' | tail -n 10
echo "--- exit code: ${CLI_EXIT} ---"
if [ "${CLI_EXIT}" = "0" ]; then
  CLI_TEST="PASS"
  RESULT="PASS"
else
  CLI_TEST="FAIL"
fi
note "CLI_TEST=${CLI_TEST}"

summary
[ "${RESULT}" = "PASS" ] && exit 0 || exit 1
