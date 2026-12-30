#!/usr/bin/env bash
# =============================================================================
# h13.sh — Hermes Provider error 唯讀診斷（App 對話回合連續 Provider error）
#
# 背景（2026-12-31 00:13–00:15）：Hermes App 已連上 VPS gateway，
#   傳訊後連續兩次回「Provider error: Kimi / Kimi Coding Plan could
#   not answer this turn」。22:44 h7 曾 CHAT TEST PASS；gateway 經
#   h12（23:51）restart 後才從 App 實測失敗。本腳本只抓證據不猜：
#   gateway 狀態、config/.env 設定檢查（金鑰只印 SET/UNSET 與長度、
#   絕不印值）、gateway 日誌錯誤行、Moonshot API 直測、9120 本機直測。
#
# 唯讀：不改任何設定、不重啟任何服務。冪等：可重跑。
# 每步獨立、失敗不中斷，最後一律印 H13 SUMMARY。
# 執行方式（root shell，兩行短版）：
#   curl -O https://pailaw.tw/h13.sh
#   bash h13.sh
# =============================================================================

# 注意：不用 set -e；任何一步失敗都照實印出、繼續下一步。

STEP_NO=0
step() {
  STEP_NO=$((STEP_NO + 1))
  echo ""
  echo "==> [STEP ${STEP_NO}] $1"
}
note() { echo "    $1"; }

HERMES_USER="hermes"
HERMES_HOME="/home/hermes"
NATIVE_DIR="${HERMES_HOME}/.hermes"
CONFIG="${NATIVE_DIR}/config.yaml"
ENVFILE="${NATIVE_DIR}/.env"

# 以 hermes 帳號執行指令的 helper（逐字沿用 h7／h10／h12 已驗證寫法）。
as_hermes() {
  local uid
  uid="$(id -u "${HERMES_USER}")"
  runuser -u "${HERMES_USER}" -- env \
    HOME="${HERMES_HOME}" \
    XDG_RUNTIME_DIR="/run/user/${uid}" \
    DBUS_SESSION_BUS_ADDRESS="unix:path=/run/user/${uid}/bus" \
    bash -lc "$1"
}

GW_STATE="unknown"
CFG_PROVIDER="unknown"
CFG_MODEL="unknown"
CFG_BASE_URL=""
KEY_STATE="UNSET"
KEY_LEN=0
API_CODE="none"
TOP_ERROR_LINE="none found"
ERR_LINES_FILE="$(mktemp /tmp/h13-errors.XXXXXX)"

# --- STEP 1：時間 + gateway 狀態 ---------------------------------------------
step "Time and hermes gateway status"
date '+NOW: %Y-%m-%d %H:%M:%S %Z'
GW_OUT="$(as_hermes 'export PATH="$HOME/.local/bin:$PATH"; hermes gateway status' 2>&1)"
GW_RC=$?
printf '%s\n' "${GW_OUT}"
if [ ${GW_RC} -ne 0 ]; then
  note "gateway status command exited non-zero (${GW_RC}); output above is the evidence."
fi
if printf '%s' "${GW_OUT}" | grep -qi 'running'; then
  GW_STATE="running"
else
  GW_STATE="not confirmed running"
fi
note "GATEWAY parsed as: ${GW_STATE}"

# --- STEP 2：設定檢查（金鑰不印值） -------------------------------------------
step "Config check: ${CONFIG} (provider/model/base_url; secrets masked) and .env KIMI_API_KEY presence"
if [ -f "${CONFIG}" ]; then
  echo "--- config.yaml relevant lines (api_key/token/secret values masked) ---"
  grep -inE 'provider|model|base_url|baseurl|api[_-]?key|token|secret' "${CONFIG}" 2>/dev/null \
    | sed -E 's/^([0-9]+:.*(api[_-]?key|token|secret)[^:]*:).*/\1 **MASKED**/I' \
    || echo "(no matching lines)"
  echo "--- end config lines ---"
  CFG_PROVIDER="$(grep -iE '^[[:space:]]*provider[[:space:]]*:' "${CONFIG}" | head -n 1 | sed -E 's/^[^:]*:[[:space:]]*//; s/[[:space:]]+$//')"
  CFG_MODEL="$(grep -iE '^[[:space:]]*model[[:space:]]*:' "${CONFIG}" | head -n 1 | sed -E 's/^[^:]*:[[:space:]]*//; s/[[:space:]]+$//')"
  CFG_BASE_URL="$(grep -iE '^[[:space:]]*base_?url[[:space:]]*:' "${CONFIG}" | head -n 1 | sed -E 's/^[^:]*:[[:space:]]*//; s/[[:space:]]+$//')"
  [ -n "${CFG_PROVIDER}" ] || CFG_PROVIDER="unknown"
  [ -n "${CFG_MODEL}" ] || CFG_MODEL="unknown"
  note "provider=${CFG_PROVIDER} model=${CFG_MODEL} base_url=${CFG_BASE_URL:-<unset>}"
else
  note "config.yaml NOT FOUND at ${CONFIG}"
fi

if [ -f "${ENVFILE}" ]; then
  RAW_KEY="$(grep -E '^KIMI_API_KEY=' "${ENVFILE}" | head -n 1 | cut -d= -f2- | tr -d '\r\n')"
  # 去掉可能的外層引號後再量長度（只量長度、不印值）
  TRIM_KEY="$(printf '%s' "${RAW_KEY}" | sed -E 's/^["'\'']//; s/["'\'']$//')"
  if [ -n "${TRIM_KEY}" ]; then
    KEY_STATE="SET"
    KEY_LEN="$(printf '%s' "${TRIM_KEY}" | wc -c)"
  else
    KEY_STATE="UNSET"
    KEY_LEN=0
  fi
  note "KIMI_API_KEY in .env: ${KEY_STATE} (length ${KEY_LEN})"
else
  note ".env NOT FOUND at ${ENVFILE}; KIMI_API_KEY: UNSET"
fi

# --- STEP 3：gateway 日誌錯誤行（關鍵證據） -----------------------------------
step "Gateway logs: journalctl --user hermes units + newest ~/.hermes/logs file; error lines last 40"
LOG_TMP="$(mktemp /tmp/h13-logs.XXXXXX)"
{
  echo "===== journalctl --user -u *hermes* (last 300) ====="
  as_hermes "journalctl --user -u '*hermes*' --no-pager -n 300" 2>&1
  echo ""
  echo "===== ~/.hermes/logs newest file (tail 300) ====="
  NEWEST_LOG="$(ls -t "${NATIVE_DIR}/logs/" 2>/dev/null | head -n 1)"
  if [ -n "${NEWEST_LOG}" ]; then
    echo "--- file: ${NATIVE_DIR}/logs/${NEWEST_LOG} ---"
    tail -n 300 "${NATIVE_DIR}/logs/${NEWEST_LOG}" 2>&1
  else
    echo "(no files under ${NATIVE_DIR}/logs/)"
  fi
} > "${LOG_TMP}" 2>&1
grep -iE 'error|fail|moonshot|kimi|401|403|429|provider' "${LOG_TMP}" > "${ERR_LINES_FILE}" 2>/dev/null || true
ERR_COUNT="$(wc -l < "${ERR_LINES_FILE}" | tr -d ' ')"
note "matched lines: ${ERR_COUNT}; last 40:"
echo "--- BEGIN error lines (last 40) ---"
tail -n 40 "${ERR_LINES_FILE}"
echo "--- END error lines ---"
TOP_ERROR_LINE="$(grep -iE 'error|fail|401|403|429' "${ERR_LINES_FILE}" | tail -n 1)"
[ -n "${TOP_ERROR_LINE}" ] || TOP_ERROR_LINE="$(tail -n 1 "${ERR_LINES_FILE}")"
[ -n "${TOP_ERROR_LINE}" ] || TOP_ERROR_LINE="none found"
rm -f "${LOG_TMP}"

# --- STEP 4：Moonshot API 直測（金鑰不印值） ----------------------------------
step "API direct test: minimal chat completion to config base_url (key never printed)"
if [ "${KEY_STATE}" = "SET" ] && [ -n "${CFG_BASE_URL}" ] && [ "${CFG_MODEL}" != "unknown" ]; then
  API_URL="${CFG_BASE_URL%/}/chat/completions"
  RESP_TMP="$(mktemp /tmp/h13-resp.XXXXXX)"
  API_CODE="$(curl -s -o "${RESP_TMP}" -w '%{http_code}' --max-time 30 \
    -X POST "${API_URL}" \
    -H "Authorization: Bearer ${TRIM_KEY}" \
    -H "Content-Type: application/json" \
    -d "{\"model\": \"${CFG_MODEL}\", \"messages\": [{\"role\": \"user\", \"content\": \"ping\"}], \"max_tokens\": 8}" 2>/dev/null)"
  [ -n "${API_CODE}" ] || API_CODE="none"
  echo "POST ${API_URL} -> HTTP ${API_CODE}"
  echo "--- response (first 300 chars) ---"
  head -c 300 "${RESP_TMP}"
  echo ""
  echo "--- end response ---"
  rm -f "${RESP_TMP}"
else
  echo "SKIPPED: key=${KEY_STATE} base_url=${CFG_BASE_URL:-<unset>} model=${CFG_MODEL}"
  API_CODE="skipped"
fi

# --- STEP 5：gateway 本機直測 ---------------------------------------------------
step "Local gateway probe: curl http://127.0.0.1:9120/"
LOCAL_CODE="$(curl -s -o /dev/null -w '%{http_code}' --max-time 10 http://127.0.0.1:9120/ 2>/dev/null)"
[ -n "${LOCAL_CODE}" ] || LOCAL_CODE="none"
echo "http://127.0.0.1:9120/ -> HTTP ${LOCAL_CODE}"

# --- SUMMARY ---------------------------------------------------------------------
echo ""
echo "==================== H13 SUMMARY ===================="
echo "GATEWAY:      ${GW_STATE}"
echo "CONFIG:       provider=${CFG_PROVIDER} model=${CFG_MODEL}"
echo "KEY:          KIMI_API_KEY ${KEY_STATE} (length ${KEY_LEN})"
echo "API DIRECT:   HTTP ${API_CODE}"
echo "LOCAL 9120:   HTTP ${LOCAL_CODE}"
echo "TOP ERROR LINE: ${TOP_ERROR_LINE}"
echo "===================================================="
echo "H13 DONE (read-only diagnostic; nothing was changed)"
rm -f "${ERR_LINES_FILE}"
