#!/usr/bin/env bash
# =============================================================================
# h5.sh — 原生 Hermes 大腦切換：暫代 Cloudflare Qwen -> Kimi 官方直連
# （以 root 在 VPS 主控台執行；h4.sh 的修正版，唯一改動點是 STEP 2）
#
# 董事長 2026-12-30 21:46 定案：就用 Vultr、原生 Hermes 直接接 Kimi、
# 主控用愛馬仕 App（連原生 gateway 的 webapp 9120）；Docker／Telegram
# 方案作廢、不去歐洲。本腳本只動原生 Hermes：不碰 Docker、不停用原生
# gateway、不改 SSH 設定；/opt/hermes/.env 只做一件事——STEP 2 把混入
# 雜訊的 BRAIN_API_KEY 清理後寫回同一行。
#
# h5 修正緣由：h4 於 2026-12-30 22:12 實跑，STEP 2 因 BRAIN_API_KEY 值
# 混入空白／控制碼（主控台輸入緩衝雜訊）判定 malformed 安全停機、未改
# 任何東西。h5 的 STEP 2 改為：正則 sk-[A-Za-z0-9]{20,} 擷取唯一候選
# -> 寫回來源檔 -> 先打 Moonshot /v1/models 驗證 HTTP 200 才採用。
#
# 官方依據（Nous Research 官方文件 hermesagent.com/docs，2026-12-30 查證）：
#   - Kimi 為一等 provider：金鑰放 ~/.hermes/.env 的 KIMI_API_KEY；
#     provider 名 kimi-coding；國際版（api.moonshot.ai）model 為
#     kimi-for-coding。官方文件沒有 api_key_env 這個鍵、也沒有
#     kimi-k3.2-flash 這個型號，兩者皆舊部署包的錯誤，不沿用。
#   - gateway 為 systemd user service（hermes-gateway），以 hermes 帳號
#     用 hermes gateway restart／status 管理（as_hermes 寫法照
#     hermes-bootstrap.sh 本機已驗證版本）。
#
# 金鑰來源：/opt/hermes/.env 的 BRAIN_API_KEY（董事長今晚親自填入的
# Kimi 金鑰）。腳本只在 VPS 內部搬移，全程不印出金鑰值。
# 冪等：可重跑。執行方式（root shell）：
#   curl -fsSL https://pailaw.tw/h5.sh -o /root/h5.sh && bash /root/h5.sh
# =============================================================================

STEP_NO=0
STEP_NAME="init"

step() {
  STEP_NO=$((STEP_NO + 1))
  STEP_NAME="$1"
  echo ""
  echo "==> [STEP ${STEP_NO}] ${STEP_NAME}"
}

fail() {
  echo ""
  echo "!!! FAILED at step ${STEP_NO} (${STEP_NAME}): $1" >&2
  echo "!!! Stopped. Nothing further was executed. This script is idempotent; fix the cause and re-run." >&2
  exit 1
}

note() { echo "    $1"; }
warn() { echo "    !! WARNING: $1"; }

HERMES_USER="hermes"
HERMES_HOME="/home/hermes"
NATIVE_DIR="${HERMES_HOME}/.hermes"
NATIVE_ENV="${NATIVE_DIR}/.env"
CONFIG="${NATIVE_DIR}/config.yaml"
SRC_ENV="/opt/hermes/.env"
BACKUP=""

# 以 hermes 帳號執行指令的 helper（帶正確 HOME 與 user systemd 環境，
# 照 hermes-bootstrap.sh 已驗證寫法）。
as_hermes() {
  local uid
  uid="$(id -u "${HERMES_USER}")"
  runuser -u "${HERMES_USER}" -- env \
    HOME="${HERMES_HOME}" \
    XDG_RUNTIME_DIR="/run/user/${uid}" \
    DBUS_SESSION_BUS_ADDRESS="unix:path=/run/user/${uid}/bus" \
    bash -lc "$1"
}

print_model_section() {
  # print_model_section <file>：印出 config.yaml 頂層 model: 段的現有內容。
  awk '
    /^model:[[:space:]]*(#.*)?$/ { inm=1; print; next }
    inm==1 && /^[^ \t#]/ { inm=0 }
    inm==1 { print }
  ' "$1"
}

# --- 前置檢查 ---------------------------------------------------------------
step "Pre-checks (root, source key present, native Hermes present)"
[ "$(id -u)" -eq 0 ] || fail "Run as root (current: $(whoami))."
id "${HERMES_USER}" >/dev/null 2>&1 || fail "User ${HERMES_USER} does not exist on this VPS."
[ -f "${SRC_ENV}" ] || fail "${SRC_ENV} not found. Stopped; no key was guessed or requested."
[ -d "${NATIVE_DIR}" ] || fail "${NATIVE_DIR} not found; native Hermes does not appear to be installed."
[ -f "${CONFIG}" ] || fail "${CONFIG} not found; nothing to switch."
note "root OK; ${SRC_ENV} and native Hermes found."

step "Extract BRAIN_API_KEY from ${SRC_ENV} (value never printed)"
RAW_KEY="$(sed -n 's/^BRAIN_API_KEY=//p' "${SRC_ENV}" | head -n 1 | tr -d '\r')"
RAW_LEN=${#RAW_KEY}
[ -n "${RAW_KEY}" ] || fail "BRAIN_API_KEY is missing or empty in ${SRC_ENV}. Stopped; the key will NOT be re-typed at this console."
# 原始值可能混入空白／控制碼（主控台輸入緩衝雜訊，h4 即因此停機）：
# 不猜、不手改，只以正則擷取候選；恰好一個相異候選才採用，零個或
# 多個相異候選一律安全停止（只印長度與候選數，不印值）。
CANDIDATES="$(printf '%s' "${RAW_KEY}" | grep -oE 'sk-[A-Za-z0-9]{20,}' | sort -u || true)"
if [ -n "${CANDIDATES}" ]; then
  CAND_COUNT="$(printf '%s\n' "${CANDIDATES}" | grep -c '')"
else
  CAND_COUNT=0
fi
[ "${CAND_COUNT}" = "1" ] || fail "Expected exactly 1 distinct sk-... candidate in BRAIN_API_KEY (source value length ${RAW_LEN}, distinct candidates found: ${CAND_COUNT}). Stopped; nothing was modified."
KIMI_KEY="${CANDIDATES}"
unset RAW_KEY CANDIDATES
note "extracted key length ${#KIMI_KEY}, source value length ${RAW_LEN}"
# 把清理過的值寫回 ${SRC_ENV} 的 BRAIN_API_KEY 行（整行取代、其餘行
# 保留；以 cat 回寫原 inode，權限維持原狀）。
TMP_SRC="$(mktemp)" || fail "mktemp failed."
awk -v k="${KIMI_KEY}" '
  BEGIN { done=0 }
  /^BRAIN_API_KEY=/ { if (!done) { print "BRAIN_API_KEY=" k; done=1 } next }
  { print }
' "${SRC_ENV}" > "${TMP_SRC}" || fail "Failed to compose cleaned ${SRC_ENV}; source file NOT modified."
cat "${TMP_SRC}" > "${SRC_ENV}" || fail "Failed to write back ${SRC_ENV}."
rm -f "${TMP_SRC}"
grep -Eq '^BRAIN_API_KEY=sk-[A-Za-z0-9]{20,}$' "${SRC_ENV}" \
  || fail "Cleaned BRAIN_API_KEY not found in ${SRC_ENV} after write-back. Stopped."
note "Cleaned BRAIN_API_KEY written back to ${SRC_ENV}."
# 採用前先驗證：用清理過的值打 Moonshot /v1/models，只印 HTTP 狀態碼；
# 200 才往下走，401 或其他一律安全停止（擷取到的不是有效金鑰）。
PRE_HTTP="$(curl -s -o /dev/null -w '%{http_code}' --max-time 20 \
  -H "Authorization: Bearer ${KIMI_KEY}" \
  https://api.moonshot.ai/v1/models 2>/dev/null)"
[ -n "${PRE_HTTP}" ] || PRE_HTTP="000"
echo "CHECK moonshot-models (key pre-check): HTTP ${PRE_HTTP}"
[ "${PRE_HTTP}" = "200" ] || fail "Extracted key did not validate against Moonshot (HTTP ${PRE_HTTP}; 401 = not a valid key). Stopped; native Hermes NOT modified."
note "Extracted key validated (HTTP 200). Proceeding."

# --- 寫入原生 .env ------------------------------------------------------------
step "Write KIMI_API_KEY into ${NATIVE_ENV} (replace same key, keep other lines)"
TMP_ENV="$(mktemp)" || fail "mktemp failed."
if [ -f "${NATIVE_ENV}" ]; then
  grep -v '^KIMI_API_KEY=' "${NATIVE_ENV}" > "${TMP_ENV}" || true
else
  warn "${NATIVE_ENV} did not exist; creating it."
  : > "${TMP_ENV}"
fi
printf 'KIMI_API_KEY=%s\n' "${KIMI_KEY}" >> "${TMP_ENV}" || fail "Failed to compose new .env."
if [ -f "${NATIVE_ENV}" ]; then
  cat "${TMP_ENV}" > "${NATIVE_ENV}" || fail "Failed to write ${NATIVE_ENV}."
else
  cp "${TMP_ENV}" "${NATIVE_ENV}" || fail "Failed to create ${NATIVE_ENV}."
fi
rm -f "${TMP_ENV}"
chown "${HERMES_USER}:${HERMES_USER}" "${NATIVE_ENV}" || fail "chown ${NATIVE_ENV} failed."
chmod 600 "${NATIVE_ENV}" || fail "chmod 600 ${NATIVE_ENV} failed."
grep -Eq '^KIMI_API_KEY=.+' "${NATIVE_ENV}" || fail "KIMI_API_KEY not found in ${NATIVE_ENV} after write."
note "KIMI_API_KEY written; ${NATIVE_ENV} is 600, owner ${HERMES_USER}."

# --- 改 config.yaml 的 model 段（保守：先驗結構，只改值） ---------------------
step "Inspect current model section of config.yaml"
SECTION_BEFORE="$(print_model_section "${CONFIG}")"
[ -n "${SECTION_BEFORE}" ] || fail "No top-level 'model:' section in ${CONFIG}. Stopped; config NOT modified."
echo "--- model section (BEFORE) ---"
printf '%s\n' "${SECTION_BEFORE}"
echo "--- end of section ---"
printf '%s' "${SECTION_BEFORE}" | grep -Eq '^[[:space:]]+provider[[:space:]]*:' \
  || fail "model section has no 'provider:' key; unexpected structure. Stopped; config NOT modified."
printf '%s' "${SECTION_BEFORE}" | grep -Eq '^[[:space:]]+(model|default)[[:space:]]*:' \
  || fail "model section has no 'model:'/'default:' key; unexpected structure. Stopped; config NOT modified."
note "Structure as expected (provider + model/default present)."

step "Backup config.yaml, then switch provider/model values in place"
BACKUP="${CONFIG}.bak-$(date +%Y%m%d-%H%M%S)"
cp -p "${CONFIG}" "${BACKUP}" || fail "Backup failed (${BACKUP}); config NOT modified."
note "Backup: ${BACKUP}"
TMP_CFG="$(mktemp)" || fail "mktemp failed."
# 只動 model 段內：provider 值 -> kimi-coding；model/default 值 ->
# kimi-for-coding；base_url 為舊 custom provider 的端點鍵（真實存在的鍵，
# 留著會把 kimi-coding 的請求導向舊端點），註解停用、原行保留可查。
# 其餘內容與格式一律原樣保留。
awk '
  /^model:[[:space:]]*(#.*)?$/ { inm=1; print; next }
  inm==1 && /^[^ \t#]/ { inm=0 }
  inm==1 && /^[[:space:]]*provider[[:space:]]*:/ {
    c=index($0, ":"); print substr($0,1,c) " kimi-coding"; next }
  inm==1 && /^[[:space:]]*(model|default)[[:space:]]*:/ {
    c=index($0, ":"); print substr($0,1,c) " kimi-for-coding"; next }
  inm==1 && /^[[:space:]]*base_url[[:space:]]*:/ {
    print "# h4-disabled (custom-provider leftover, kept as comment): " $0; next }
  { print }
' "${CONFIG}" > "${TMP_CFG}" || fail "awk edit failed; config NOT modified."
cat "${TMP_CFG}" > "${CONFIG}" || fail "Failed to write ${CONFIG}. Restore from ${BACKUP} if needed."
rm -f "${TMP_CFG}"
SECTION_AFTER="$(print_model_section "${CONFIG}")"
echo "--- model section (AFTER) ---"
printf '%s\n' "${SECTION_AFTER}"
echo "--- end of section ---"
printf '%s' "${SECTION_AFTER}" | grep -Eq '^[[:space:]]+provider[[:space:]]*:[[:space:]]*"?kimi-coding"?' \
  || fail "provider was not switched to kimi-coding. Restore from ${BACKUP}."
printf '%s' "${SECTION_AFTER}" | grep -Eq '^[[:space:]]+(model|default)[[:space:]]*:[[:space:]]*"?kimi-for-coding"?' \
  || fail "model id was not switched to kimi-for-coding. Restore from ${BACKUP}."
note "config.yaml model section switched: provider=kimi-coding, model=kimi-for-coding."

# --- 重啟 gateway（官方指令） --------------------------------------------------
step "Restart native gateway (official: hermes gateway restart)"
if as_hermes 'export PATH="$HOME/.local/bin:$PATH"; hermes gateway restart'; then
  note "hermes gateway restart: OK"
else
  warn "hermes gateway restart failed; falling back to stop + start."
  as_hermes 'export PATH="$HOME/.local/bin:$PATH"; hermes gateway stop' || true
  sleep 3
  as_hermes 'export PATH="$HOME/.local/bin:$PATH"; hermes gateway start' \
    || fail "hermes gateway start failed. Check: hermes gateway status"
  note "hermes gateway start: OK"
fi
sleep 5

# --- 驗證（只印英文狀態行） -----------------------------------------------------
step "Verify: gateway status"
GW_OUT="$(as_hermes 'export PATH="$HOME/.local/bin:$PATH"; hermes gateway status' 2>&1)" || true
printf '%s\n' "${GW_OUT}"

step "Verify: webapp port 9120 listening"
WEBAPP_OK=0
for _i in 1 2 3 4 5 6; do
  if ss -tln 2>/dev/null | grep -Eq ':9120[[:space:]]'; then WEBAPP_OK=1; break; fi
  sleep 5
done
if [ "${WEBAPP_OK}" -eq 1 ]; then
  echo "CHECK webapp-9120: LISTENING"
else
  echo "CHECK webapp-9120: NOT LISTENING"
fi

step "Verify: Moonshot API reachable with KIMI_API_KEY (status code only)"
HTTP_CODE="$(curl -s -o /dev/null -w '%{http_code}' --max-time 20 \
  -H "Authorization: Bearer ${KIMI_KEY}" \
  https://api.moonshot.ai/v1/models 2>/dev/null)"
[ -n "${HTTP_CODE}" ] || HTTP_CODE="000"
echo "CHECK moonshot-models: HTTP ${HTTP_CODE}"

step "Verify: one-shot chat test via kimi-coding / kimi-for-coding"
CHAT_RAW="$(as_hermes 'export PATH="$HOME/.local/bin:$PATH"; printf "%s\n" "回覆兩個字：收到" | timeout 120 hermes chat --provider kimi-coding --model kimi-for-coding' 2>&1)" || true
CHAT_CLEAN="$(printf '%s' "${CHAT_RAW}" | sed 's/\x1b\[[0-9;]*[A-Za-z]//g')"
if printf '%s' "${CHAT_CLEAN}" | grep -q '收到'; then
  CHAT_RESULT="PASS"
else
  CHAT_RESULT="FAIL"
fi
REPLY_PREVIEW="$(printf '%s' "${CHAT_CLEAN}" | grep -v '^[[:space:]]*$' | tail -n 1 | cut -c1-20)"
echo "CHAT TEST: ${CHAT_RESULT}"
echo "CHAT REPLY (first 20 chars of last line): ${REPLY_PREVIEW}"
echo "--- chat output (last 8 lines, for diagnosis) ---"
printf '%s\n' "${CHAT_CLEAN}" | tail -n 8
echo "--- end of chat output ---"

unset KIMI_KEY

echo ""
echo "==================== H5 SUMMARY ===================="
echo "KEY:     KIMI_API_KEY written to ${NATIVE_ENV} (600, owner ${HERMES_USER})"
echo "CONFIG:  provider=kimi-coding, model=kimi-for-coding"
echo "BACKUP:  ${BACKUP}"
if [ "${WEBAPP_OK}" -eq 1 ]; then
  echo "WEBAPP:  9120 LISTENING"
else
  echo "WEBAPP:  9120 NOT LISTENING"
fi
echo "MOONSHOT API: HTTP ${HTTP_CODE}"
echo "CHAT TEST: ${CHAT_RESULT}"
echo "===================================================="
echo "H5 DONE"
