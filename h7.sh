#!/usr/bin/env bash
# =============================================================================
# h7.sh — 原生 Hermes 大腦切換：暫代 Cloudflare Qwen -> Kimi 官方直連
# （以 root 在 VPS 主控台執行；h6.sh 的修正版，唯一改動點是 STEP 2）
#
# 董事長 2026-12-30 21:46 定案：就用 Vultr、原生 Hermes 直接接 Kimi、
# 主控用愛馬仕 App（連原生 gateway 的 webapp 9120）；Docker／Telegram
# 方案作廢、不去歐洲。本腳本只動原生 Hermes：不碰 Docker、不停用原生
# gateway、不改 SSH 設定；/opt/hermes/.env 只做一件事——STEP 2 把一把
# 驗證過的乾淨 Kimi 金鑰寫回 BRAIN_API_KEY 同一行。
#
# h5 修正緣由：h4 於 2026-12-30 22:12 實跑，STEP 2 因 BRAIN_API_KEY 值
# 混入空白／控制碼（主控台輸入緩衝雜訊）判定 malformed 安全停機、未改
# 任何東西。h5 的 STEP 2 改為：正則 sk-[A-Za-z0-9]{20,} 擷取唯一候選
# -> 寫回來源檔 -> 先打 Moonshot /v1/models 驗證 HTTP 200 才採用。
#
# h6 修正緣由：h5 於 2026-12-30 22:20 實跑，STEP 2 擷取候選為 0——
# BRAIN_API_KEY 值長 155 字元、無任何 sk- 連續字串：當初經 noVNC 主控
# 台輸入時雜訊已交錯混入值內部，原值不可救、擷取路線到此為止。且同一
# 截圖證實 noVNC 輸入仍會偶發混入雜字，故 h6 的 STEP 2 改為「互動輸入
# ＋即時驗證」迴圈：read -s 不回顯讀入金鑰 -> 去除全部空白 -> 驗格式
# ^sk-[A-Za-z0-9]{20,}$ -> 立即打 Moonshot /v1/models 驗 HTTP 200，
# 最多 5 次；接受後才寫回來源檔。STEP 1 與 3–5 與 h5 逐字相同。
#
# h7 修正緣由：h6 於 2026-12-30 22:36 實跑，STEP 2 連續 3 次印
# 「format check failed (length 62)」——董事長輸入的字串三次長度都
# 是 62（同一份存檔內容、輸入本身一致），卻被我方自訂正則
# ^sk-[A-Za-z0-9]{20,}$ 擋下：該字串可能含底線／橫線等英數以外字
# 元或字首格式不同。金鑰真偽不該由我方猜的格式決定，故 h7 的
# STEP 2 拿掉一切字元格式正則：只做長度 >= 20 的最低限度檢查，
# 並在每次送驗前印一行無洩漏診斷（長度與是否 sk- 開頭的布林），
# 其餘一律交 Moonshot API 本人以 HTTP 200 判定。STEP 1 與 3–5
# 與 h6 逐字相同。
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
# 金鑰來源：STEP 2 執行時在主控台互動輸入（不回顯、即時向 Moonshot
# 驗證），驗過後寫回 /opt/hermes/.env 的 BRAIN_API_KEY 並寫入原生
# ~/.hermes/.env。腳本全程不印出金鑰值（只印長度與 HTTP 狀態碼）。
# 冪等：可重跑。執行方式（root shell）：
#   curl -fsSL https://pailaw.tw/h7.sh -o /root/h7.sh && bash /root/h7.sh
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

step "Enter a clean Kimi API key interactively (hidden input, validated live)"
# ${SRC_ENV} 裡現有的 BRAIN_API_KEY 已證實不可救（h5 實跑：值長 155
# 字元、無 sk- 連續字串，雜訊交錯混入值內部），不再嘗試擷取。改為互
# 動輸入：read -s 不回顯、去除全部空白後驗格式、立即打 Moonshot 驗
# 證，最多 5 次；noVNC 輸入偶發混入雜字，故不假設一次打對。stdin
# 不是 tty 時直接停止，絕不靜默讀取。
# h7 修正：h6 實跑連續 3 次被上述格式正則擋下（輸入三次長度都是
# 62、內容一致），故本版拿掉字元格式正則——只做長度 >= 20 的最
# 低限度檢查，送驗前印一行無洩漏診斷（長度＋是否 sk- 開頭），真
# 偽一律由 Moonshot API 以 HTTP 200 判定。
if [ ! -t 0 ]; then
  fail "stdin is not a TTY; the key cannot be prompted for interactively. Run this script directly in the console (not via a pipe)."
fi
KIMI_KEY=""
ATTEMPT=0
while [ "${ATTEMPT}" -lt 5 ]; do
  ATTEMPT=$((ATTEMPT + 1))
  printf '    Paste or type the Kimi API key, then Enter (input hidden): '
  RAW_INPUT=""
  IFS= read -r -s RAW_INPUT < /dev/tty || fail "Failed to read from /dev/tty. Stopped; nothing was modified."
  echo ""
  # 去除全部空白字元（主控台輸入偶發混入空白雜訊）；全程不印任何
  # 金鑰字元，只印長度、是否 sk- 開頭的布林與 HTTP 狀態碼。
  CLEAN_INPUT="$(printf '%s' "${RAW_INPUT}" | tr -d '[:space:]')"
  unset RAW_INPUT
  # 最低限度檢查只有長度：金鑰可能含底線／橫線等字元或不同字首，
  # 不得再以任何字元格式正則擋下輸入；真偽交 Moonshot API 判定。
  if [ "${#CLEAN_INPUT}" -lt 20 ]; then
    warn "attempt ${ATTEMPT}/5: input too short (length ${#CLEAN_INPUT}, need >= 20); try again."
    unset CLEAN_INPUT
    continue
  fi
  case "${CLEAN_INPUT}" in
    sk-*) SK_PREFIX="yes" ;;
    *)    SK_PREFIX="no" ;;
  esac
  echo "    input length ${#CLEAN_INPUT}, starts with sk-: ${SK_PREFIX}"
  TRY_HTTP="$(curl -s -o /dev/null -w '%{http_code}' --max-time 20 \
    -H "Authorization: Bearer ${CLEAN_INPUT}" \
    https://api.moonshot.ai/v1/models 2>/dev/null)"
  [ -n "${TRY_HTTP}" ] || TRY_HTTP="000"
  echo "    CHECK moonshot-models (attempt ${ATTEMPT}): HTTP ${TRY_HTTP}"
  if [ "${TRY_HTTP}" = "200" ]; then
    KIMI_KEY="${CLEAN_INPUT}"
    unset CLEAN_INPUT
    note "Key validated (HTTP 200) on attempt ${ATTEMPT}."
    break
  fi
  warn "did not validate (HTTP ${TRY_HTTP}), try again"
  unset CLEAN_INPUT
done
[ -n "${KIMI_KEY}" ] || fail "No valid Kimi API key after 5 attempts. Stopped; nothing was modified (${SRC_ENV} and native Hermes untouched)."
note "accepted key length ${#KIMI_KEY}"
# 把驗證過的值寫回 ${SRC_ENV} 的 BRAIN_API_KEY 行（整行取代、其餘行
# 保留；以 cat 回寫原 inode，權限維持原狀），再驗該行與接受值完全
# 一致（不驗字元格式；格式真偽已由 Moonshot API 判定）。
TMP_SRC="$(mktemp)" || fail "mktemp failed."
awk -v k="${KIMI_KEY}" '
  BEGIN { done=0 }
  /^BRAIN_API_KEY=/ { if (!done) { print "BRAIN_API_KEY=" k; done=1 } next }
  { print }
' "${SRC_ENV}" > "${TMP_SRC}" || fail "Failed to compose updated ${SRC_ENV}; source file NOT modified."
cat "${TMP_SRC}" > "${SRC_ENV}" || fail "Failed to write back ${SRC_ENV}."
rm -f "${TMP_SRC}"
grep -Fxq "BRAIN_API_KEY=${KIMI_KEY}" "${SRC_ENV}" \
  || fail "Validated BRAIN_API_KEY not found in ${SRC_ENV} after write-back. Stopped."
note "Validated BRAIN_API_KEY written back to ${SRC_ENV}."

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
echo "==================== H7 SUMMARY ===================="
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
echo "H7 DONE"
