#!/usr/bin/env bash
# =============================================================================
# h14.sh — Hermes Provider error 唯讀診斷・續（鎖定 config 結構與失敗時間窗）
#
# 背景：h13 已確認 gateway running、KIMI_API_KEY SET（長度 62）、
#   9120 回 302；但 config 只讀到 provider=kimi-coding、model=unknown、
#   base_url=unset，且 h13 的日誌 grep 被 plugin registered 行淹沒，
#   沒抓到 2026-12-30 00:13／00:15 CST（16:13／16:15 UTC）對話失敗
#   的真正錯誤行。本腳本：完整印 config 結構（遮罩後）、鎖定
#   16:10–16:20 UTC 時間窗抓日誌、查 log 檔、查進程新鮮度
#   （gateway 是否在 h7 改設定 14:44 UTC 之後重啟過）。
#
# 唯讀：不改任何設定、不重啟任何服務。冪等：可重跑。
# 每步獨立、失敗不中斷，最後一律印 H14 SUMMARY。金鑰值絕不印出。
# 執行方式（root shell，兩行短版）：
#   curl -O https://pailaw.tw/h14.sh
#   bash h14.sh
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

# 金鑰類欄位遮罩（key/token/secret/password 出現在欄位名時，值整段換成 **MASKED**）
MASK_SED='s/^([[:space:]]*[^:]*([Kk]ey|[Tt]oken|[Ss]ecret|[Pp]assword)[^:]*:).*/\1 **MASKED**/'

# 以 hermes 帳號執行指令的 helper（逐字沿用 h7／h10／h12／h13 已驗證寫法）。
as_hermes() {
  local uid
  uid="$(id -u "${HERMES_USER}")"
  runuser -u "${HERMES_USER}" -- env \
    HOME="${HERMES_HOME}" \
    XDG_RUNTIME_DIR="/run/user/${uid}" \
    DBUS_SESSION_BUS_ADDRESS="unix:path=/run/user/${uid}/bus" \
    bash -lc "$1"
}

WIN_SINCE="2026-12-30 16:10:00"
WIN_UNTIL="2026-12-30 16:20:00"
JOURNAL_SOURCE="unknown"
REAL_ERROR="NONE FOUND"
GW_STARTED="unknown"
CFG_MTIME="unknown"
MODEL_LINES_FILE="$(mktemp /tmp/h14-model-lines.XXXXXX)"
WIN_FILE="$(mktemp /tmp/h14-window.XXXXXX)"

# --- STEP 1：完整 config（遮罩後全文）+ .hermes 目錄清單 -----------------------
step "Full config.yaml (secrets masked) + ls -la ${NATIVE_DIR}/"
if [ -f "${CONFIG}" ]; then
  echo "--- BEGIN config.yaml (masked) ---"
  sed -E "${MASK_SED}" "${CONFIG}"
  echo "--- END config.yaml ---"
else
  note "config.yaml NOT FOUND at ${CONFIG}"
fi
echo "--- ls -la ${NATIVE_DIR}/ ---"
ls -la "${NATIVE_DIR}/" 2>&1

# --- STEP 2：鎖定時間窗日誌（16:10–16:20 UTC） --------------------------------
step "Journal window ${WIN_SINCE} .. ${WIN_UNTIL} (registered lines removed, then error filter)"
RAW_WIN="$(mktemp /tmp/h14-rawwin.XXXXXX)"
as_hermes "journalctl --user -u '*hermes*' --no-pager --since '${WIN_SINCE}' --until '${WIN_UNTIL}'" > "${RAW_WIN}" 2>&1
if grep -qiE 'no entries|no journal files' "${RAW_WIN}" || [ ! -s "${RAW_WIN}" ]; then
  note "unit pattern '*hermes*' produced no entries; falling back to full user journal for the window."
  as_hermes "journalctl --user --no-pager --since '${WIN_SINCE}' --until '${WIN_UNTIL}'" > "${RAW_WIN}" 2>&1
  JOURNAL_SOURCE="journalctl --user (no -u filter; '*hermes*' had no entries)"
else
  JOURNAL_SOURCE="journalctl --user -u '*hermes*'"
fi
grep -v -i 'registered' "${RAW_WIN}" \
  | grep -iE 'error|warn|fail|exception|traceback|401|403|404|429|provider|kimi|moonshot|chat' \
  > "${WIN_FILE}" 2>/dev/null || true
WIN_COUNT="$(wc -l < "${WIN_FILE}" | tr -d ' ')"
note "journal source: ${JOURNAL_SOURCE}"
note "matched lines in window: ${WIN_COUNT}"
echo "--- BEGIN window lines ---"
cat "${WIN_FILE}"
echo "--- END window lines ---"
REAL_ERROR="$(grep -iE 'error|fail|exception|traceback|401|403|404|429' "${WIN_FILE}" | head -n 1)"
[ -n "${REAL_ERROR}" ] || REAL_ERROR="NONE FOUND"
rm -f "${RAW_WIN}"

# --- STEP 3：Log 檔補查 ---------------------------------------------------------
step "Log files: ls -lt /home/hermes/logs/ top 5; newest two files error grep (fallback: ${NATIVE_DIR}/logs/)"
LOG_DIR=""
if [ -d "${HERMES_HOME}/logs" ] && [ -n "$(ls -A "${HERMES_HOME}/logs" 2>/dev/null)" ]; then
  LOG_DIR="${HERMES_HOME}/logs"
elif [ -d "${NATIVE_DIR}/logs" ]; then
  LOG_DIR="${NATIVE_DIR}/logs"
  note "/home/hermes/logs/ empty or missing; using ${LOG_DIR}"
fi
if [ -n "${LOG_DIR}" ]; then
  echo "--- ls -lt ${LOG_DIR}/ (top 5) ---"
  ls -lt "${LOG_DIR}/" 2>&1 | head -n 6
  for LF in $(ls -t "${LOG_DIR}" 2>/dev/null | head -n 2); do
    echo "--- grep errors in: ${LOG_DIR}/${LF} (tail 30) ---"
    grep -iE 'error|fail|exception|401|403|404|429' "${LOG_DIR}/${LF}" 2>/dev/null | tail -n 30 || echo "(no matches)"
  done
else
  note "no log directory found at /home/hermes/logs or ${NATIVE_DIR}/logs"
fi

# --- STEP 4：進程新鮮度 ---------------------------------------------------------
step "Freshness: stat config/.env, hermes user units, ActiveEnterTimestamp"
if [ -f "${CONFIG}" ]; then
  stat -c '%y %n' "${CONFIG}"
  CFG_MTIME="$(stat -c '%y' "${CONFIG}")"
else
  note "config.yaml missing; mtime unknown"
fi
[ -f "${ENVFILE}" ] && stat -c '%y %n' "${ENVFILE}"
echo "--- systemctl --user list-units '*hermes*' ---"
as_hermes "systemctl --user list-units '*hermes*' --no-pager" 2>&1
echo "--- ActiveEnterTimestamp per hermes unit ---"
UNIT_LIST="$(as_hermes "systemctl --user list-units --all '*hermes*' --no-legend --no-pager" 2>/dev/null | awk '{print $1}' | grep -v '^$')"
if [ -n "${UNIT_LIST}" ]; then
  for U in ${UNIT_LIST}; do
    TS="$(as_hermes "systemctl --user show '${U}' -p ActiveEnterTimestamp --value" 2>/dev/null)"
    echo "${U}: ActiveEnterTimestamp=${TS:-unknown}"
    case "${U}" in
      *gateway*) GW_STARTED="${TS:-unknown}" ;;
    esac
  done
  if [ "${GW_STARTED}" = "unknown" ]; then
    FIRST_U="$(printf '%s\n' "${UNIT_LIST}" | head -n 1)"
    GW_STARTED="$(as_hermes "systemctl --user show '${FIRST_U}' -p ActiveEnterTimestamp --value" 2>/dev/null)"
    [ -n "${GW_STARTED}" ] || GW_STARTED="unknown"
    note "no unit with 'gateway' in name; GATEWAY STARTED uses first unit: ${FIRST_U}"
  fi
else
  note "no hermes user units listed"
fi
note "reference: h7 changed settings at 2026-12-30 14:44 UTC (22:44 CST); gateway started AFTER that means it picked up the new config."

# --- SUMMARY ---------------------------------------------------------------------
echo ""
echo "==================== H14 SUMMARY ===================="
echo "CONFIG MODEL LINES:"
if [ -f "${CONFIG}" ]; then
  grep -inE 'model|default' "${CONFIG}" | sed -E "${MASK_SED}" > "${MODEL_LINES_FILE}" 2>/dev/null || true
  if [ -s "${MODEL_LINES_FILE}" ]; then
    cat "${MODEL_LINES_FILE}"
  else
    echo "(no lines containing model/default in config.yaml)"
  fi
else
  echo "(config.yaml not found)"
fi
echo "REAL ERROR: ${REAL_ERROR}"
echo "GATEWAY STARTED: ${GW_STARTED}"
echo "CONFIG MTIME: ${CFG_MTIME}"
echo "===================================================="
echo "H14 DONE (read-only diagnostic; nothing was changed)"
rm -f "${MODEL_LINES_FILE}" "${WIN_FILE}"
