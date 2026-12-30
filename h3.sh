#!/usr/bin/env bash
# =============================================================================
# h3.sh — Hermes 續跑腳本（以 root 在 VPS 主控台執行）
# 接續 h.sh 未完的部分：h.sh 已完成 sudoers／sudo 驗證／root 密碼鎖定；
# 本腳本處理「pm install failed」修復後的重跑：
#   (a) 印出上次部署紀錄的診斷關鍵字（node／libatomic 相關）
#   (b) 重跑 hermes-run.sh（自動抓含 libatomic1 的新版 Dockerfile），
#       並自行驗證 docker build 真的成功（不採信 hermes-run.sh 的 exit code）
#   (c) 互動填入 .env 秘密（留空＝保留既有值）
#   (d) 停用原生 gateway   (e) 啟動容器並印狀態與日誌
# 原則：逐步檢查、失敗即停並印出原因（不用 set -e）。
# 本腳本不含任何秘密值；金鑰與 token 由執行者當場貼上（不回顯、不入紀錄）。
# 執行方式（root shell）：curl -fsSL https://pailaw.tw/h3.sh -o /root/h3.sh && bash /root/h3.sh
# =============================================================================

STEP_NO=0
STEP_NAME="初始化"

step() {
  STEP_NO=$((STEP_NO + 1))
  STEP_NAME="$1"
  echo ""
  echo "==> [步驟 ${STEP_NO}] ${STEP_NAME}"
}

fail() {
  echo ""
  echo "!!! 失敗：步驟 ${STEP_NO}「${STEP_NAME}」：$1" >&2
  echo "!!! 已停止，後續步驟未執行。處理後可重跑本腳本（冪等）。" >&2
  exit 1
}

note() { echo "    $1"; }
warn() { echo "    !! 警告：$1"; }

DEPLOY_DIR="/opt/hermes"
ENV_FILE="${DEPLOY_DIR}/.env"
DEPLOY_LOG="/root/hermes-deploy.log"
RUN_SH="/root/hermes-run.sh"
RUN_LOG="/root/hermes-run3.log"
VERIFY_LOG="/root/hermes-build-verify.log"
TG_USER_ID="8207592524"
FINAL_MISSING=""

# --- 前置檢查 ---------------------------------------------------------------
step "檢查執行身分與前置狀態"
[ "$(id -u)" -eq 0 ] || fail "請以 root 身分執行（目前身分：$(whoami)）。"
[ -d "${DEPLOY_DIR}" ] || fail "找不到 ${DEPLOY_DIR}，請先成功跑過一次 hermes-run.sh 部署再執行本腳本。"
note "目前身分：root；${DEPLOY_DIR} 存在，通過。"

# --- (a) 診斷 ---------------------------------------------------------------
step "診斷：上次部署紀錄中的失敗關鍵字（node／libatomic 相關）"
if [ -f "${DEPLOY_LOG}" ]; then
  DIAG="$(grep -nE '✗|libatomic|exited 127|download failed' "${DEPLOY_LOG}" | head -20)"
  if [ -n "${DIAG}" ]; then
    echo "${DIAG}"
  else
    warn "${DEPLOY_LOG} 中未命中關鍵字（可能已被覆寫或錯誤型態不同），不中斷，繼續重跑。"
  fi
else
  warn "找不到 ${DEPLOY_LOG}，略過診斷，不中斷。"
fi

# --- (b) 重跑部署 + 自行驗證 build ------------------------------------------
step "重跑部署 hermes-run.sh（自動抓新版套件，含 libatomic1 修復）"
curl -fsSL https://pailaw.tw/hermes-run.sh -o "${RUN_SH}" || fail "下載 https://pailaw.tw/hermes-run.sh 失敗，部署未重跑。"
bash "${RUN_SH}" > "${RUN_LOG}" 2>&1
tail -n 15 "${RUN_LOG}"
note "hermes-run.sh 已跑完（完整紀錄：${RUN_LOG} 與 ${DEPLOY_LOG}）。注意：該腳本經 tee 輸出，exit code 不可信，下一步自行驗證 build。"

step "自行驗證 docker build 成功（在 ${DEPLOY_DIR} 重跑 docker compose build 並檢查映像）"
(cd "${DEPLOY_DIR}" && docker compose build) > "${VERIFY_LOG}" 2>&1
BUILD_RC=$?
if [ "${BUILD_RC}" -ne 0 ]; then
  echo ""
  echo "!!! docker compose build 驗證失敗（exit ${BUILD_RC}），以下為驗證紀錄末 30 行（完整紀錄：${VERIFY_LOG}）："
  tail -n 30 "${VERIFY_LOG}"
  echo "!!! 已停止：未填 .env、未停用原生 gateway、未啟動容器。"
  exit 1
fi
IMG_ID="$(cd "${DEPLOY_DIR}" && docker compose images -q hermes 2>/dev/null | head -n 1)"
if [ -z "${IMG_ID}" ]; then
  IMG_ID="$(docker images -q hermes-hermes 2>/dev/null | head -n 1)"
fi
if [ -z "${IMG_ID}" ]; then
  echo ""
  echo "!!! build 雖回傳成功，但查不到 hermes 映像，以下為驗證紀錄末 30 行（完整紀錄：${VERIFY_LOG}）："
  tail -n 30 "${VERIFY_LOG}"
  echo "!!! 已停止：未填 .env、未停用原生 gateway、未啟動容器。"
  exit 1
fi
note "build 驗證通過：docker compose build exit 0，hermes 映像存在（ID：${IMG_ID}）。"

# --- (c) .env 秘密 -----------------------------------------------------------
step "填入 ${ENV_FILE} 的秘密欄位（貼上時不回顯，請勿把值貼到任何對話或文件；已有值直接按 Enter 即保留）"
[ -f "${ENV_FILE}" ] || fail "找不到 ${ENV_FILE}（部署未產生 .env），無法填值。"

set_env() {
  # set_env <KEY> <VALUE>：.env 有該欄位就整行替換、沒有就附加；不動其他欄位。
  local key="$1" val="$2" esc
  esc="$(printf '%s' "${val}" | sed 's/[&|\\]/\\&/g')"
  if grep -q "^${key}=" "${ENV_FILE}"; then
    sed -i "s|^${key}=.*|${key}=${esc}|" "${ENV_FILE}" || return 1
  else
    echo "${key}=${val}" >> "${ENV_FILE}" || return 1
  fi
}

env_has_value() {
  # env_has_value <KEY>：.env 中該欄位存在且值非空則回傳 0。
  grep -Eq "^$1=.+" "${ENV_FILE}"
}

read_secret() {
  # read_secret <提示文字>：自 /dev/tty 讀入一行（不回顯），結果存入 REPLY_VAL。
  local prompt="$1"
  REPLY_VAL=""
  if [ -r /dev/tty ]; then
    read -r -s -p "${prompt}" REPLY_VAL < /dev/tty || REPLY_VAL=""
    echo "" > /dev/tty
  else
    warn "目前環境沒有互動終端（/dev/tty），本項無法輸入，跳過。"
  fi
}

if env_has_value "BRAIN_API_KEY"; then
  note "BRAIN_API_KEY 已有值（先前已填），直接按 Enter 保留，貼上新值則覆蓋。"
fi
read_secret "請貼上 BRAIN_API_KEY（Kimi API 金鑰，留空＝保留既有值）："
if [ -n "${REPLY_VAL}" ]; then
  set_env "BRAIN_API_KEY" "${REPLY_VAL}" || fail "寫入 BRAIN_API_KEY 失敗。"
  note "BRAIN_API_KEY 已寫入（值不顯示）。"
else
  note "BRAIN_API_KEY 留空，保留既有值。"
fi
REPLY_VAL=""

if env_has_value "TELEGRAM_BOT_TOKEN"; then
  note "TELEGRAM_BOT_TOKEN 已有值（先前已填），直接按 Enter 保留，貼上新值則覆蓋。"
fi
read_secret "請貼上 TELEGRAM_BOT_TOKEN（BotFather 的 token，留空＝保留既有值）："
if [ -n "${REPLY_VAL}" ]; then
  set_env "TELEGRAM_BOT_TOKEN" "${REPLY_VAL}" || fail "寫入 TELEGRAM_BOT_TOKEN 失敗。"
  note "TELEGRAM_BOT_TOKEN 已寫入（值不顯示）。"
else
  note "TELEGRAM_BOT_TOKEN 留空，保留既有值。"
fi
REPLY_VAL=""

set_env "TELEGRAM_ALLOWED_USER_IDS" "${TG_USER_ID}" || fail "寫入 TELEGRAM_ALLOWED_USER_IDS 失敗。"
note "TELEGRAM_ALLOWED_USER_IDS 已寫入白名單（董事長本人）。"
chmod 600 "${ENV_FILE}" || warn "chmod 600 ${ENV_FILE} 失敗（不中止）。"

# 依 .env 最終內容盤點仍缺欄位（不顯示值）。
for key in BRAIN_API_KEY TELEGRAM_BOT_TOKEN; do
  if ! env_has_value "${key}"; then
    FINAL_MISSING="${FINAL_MISSING} ${key}"
  fi
done
if [ -n "${FINAL_MISSING}" ]; then
  warn ".env 仍缺欄位：${FINAL_MISSING}（容器仍會啟動，但對應功能未通，補填後重啟 hermes 容器即可）。"
else
  note ".env 秘密欄位齊備（BRAIN_API_KEY、TELEGRAM_BOT_TOKEN、TELEGRAM_ALLOWED_USER_IDS）。"
fi

# --- (d) 停用原生 gateway ----------------------------------------------------
step "停用原生 hermes-gateway（避免與 Docker 版雙重 polling）"
if su - hermes -c 'systemctl --user disable --now hermes-gateway' 2>/dev/null; then
  note "原生 hermes-gateway 已停用並取消自啟。"
else
  warn "停用原生 gateway 失敗或該服務不存在（只警告，不中斷）。若原生版仍在運行，請日後手動停用，以免雙重 polling。"
fi

# --- (e) 啟動容器 ------------------------------------------------------------
step "啟動 Hermes 容器（docker compose up -d）"
(cd "${DEPLOY_DIR}" && docker compose up -d) || fail "docker compose up -d 失敗，請看上方輸出。"
sleep 10
(cd "${DEPLOY_DIR}" && docker compose ps) || warn "docker compose ps 失敗（不中止）。"
echo ""
echo "--- hermes 容器最近 20 行日誌 ---"
(cd "${DEPLOY_DIR}" && docker compose logs --tail=20 hermes) || warn "讀取 hermes 容器日誌失敗（不中止）。"

echo ""
if [ -n "${FINAL_MISSING}" ]; then
  echo "！！ 缺項（.env 尚未填入）：${FINAL_MISSING}"
  echo "！！ 補法：填入 ${ENV_FILE} 對應欄位後，執行 cd ${DEPLOY_DIR} && docker compose restart hermes 即可。"
fi
echo "==================================================================="
echo "HERMES 啟動完成"
echo "==================================================================="
