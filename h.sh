#!/usr/bin/env bash
# =============================================================================
# h.sh — Hermes 一鍵完成腳本（以 root 在 VPS 主控台執行）
# 接續 hermes-run.sh 未完的部分，一次做完：
#   (a) 授權 hermes 免密碼 sudo  (b) 加入 sudo 群組  (c) 驗證 sudo 可用
#   (d) 鎖定已外洩的 root 密碼   (e) 重跑部署（重試 docker build）
#   (f) 互動填入 .env 秘密       (g) 停用原生 gateway (h) 啟動容器
# 原則：逐步檢查、失敗即停並印出原因（不用 set -e）；
#       sudo 驗證未通過前，絕不鎖定 root 密碼。
# 本腳本不含任何秘密值；金鑰與 token 由執行者當場貼上（不回顯、不入紀錄）。
# 執行方式（root shell）：curl -fsSL https://pailaw.tw/h.sh -o /root/h.sh && bash /root/h.sh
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
RUN2="/root/hermes-run2.sh"
RUN2_LOG="/root/hermes-run2.log"
TG_USER_ID="8207592524"
MISSING=""

# --- 前置檢查 ---------------------------------------------------------------
step "檢查執行身分與前置狀態"
[ "$(id -u)" -eq 0 ] || fail "請以 root 身分執行（目前身分：$(whoami)）。"
id hermes >/dev/null 2>&1 || fail "主機上沒有 hermes 帳號，請先成功跑過一次 hermes-run.sh 部署再執行本腳本。"
note "目前身分：root；hermes 帳號存在，通過。"

# --- (a) sudoers -------------------------------------------------------------
step "寫入 /etc/sudoers.d/hermes（hermes 免密碼 sudo）並以 visudo 驗證"
command -v visudo >/dev/null 2>&1 || fail "找不到 visudo（sudo 套件未安裝？），無法驗證 sudoers，中止。"
echo 'hermes ALL=(ALL) NOPASSWD:ALL' > /etc/sudoers.d/hermes || fail "寫入 /etc/sudoers.d/hermes 失敗。"
chmod 440 /etc/sudoers.d/hermes || fail "chmod 440 /etc/sudoers.d/hermes 失敗。"
if visudo -cf /etc/sudoers.d/hermes >/dev/null 2>&1; then
  note "visudo 驗證通過：$(visudo -cf /etc/sudoers.d/hermes 2>&1 | tail -n 1)"
else
  rm -f /etc/sudoers.d/hermes
  fail "visudo 驗證失敗，已移除剛寫入的 /etc/sudoers.d/hermes，請先修復 sudoers 環境再重跑。"
fi

# --- (b) sudo 群組 -----------------------------------------------------------
step "把 hermes 加入 sudo 群組"
usermod -aG sudo hermes || fail "usermod -aG sudo hermes 失敗。"
note "hermes 目前群組：$(id -nG hermes)"

# --- (c) 驗證 sudo -----------------------------------------------------------
step "驗證 hermes 的 sudo 可用（sudo -n whoami 必須回傳 root）"
SUDO_OUT="$(su - hermes -c 'sudo -n whoami' 2>/dev/null)"
if [ "${SUDO_OUT}" = "root" ]; then
  note "驗證通過：hermes 可免密碼 sudo 成 root，可以安全鎖定 root 密碼。"
else
  fail "sudo 驗證失敗（回傳值：${SUDO_OUT:-<空白>}）。root 密碼「尚未」鎖定，請先處理 sudo，不要自行鎖 root。"
fi

# --- (d) 鎖定 root 密碼 ------------------------------------------------------
step "鎖定 root 密碼（外洩密碼作廢；日後管理走 hermes 金鑰＋sudo）"
passwd -l root || fail "passwd -l root 失敗，root 密碼未鎖定。"
note "root 密碼已鎖定。"

# --- (e) 重跑部署 ------------------------------------------------------------
step "重跑部署 hermes-run.sh（重試 docker build 至「部署完成但未啟動」）"
curl -fsSL https://pailaw.tw/hermes-run.sh -o "${RUN2}" || fail "下載 https://pailaw.tw/hermes-run.sh 失敗，部署未重跑。"
bash "${RUN2}" > "${RUN2_LOG}" 2>&1
RUN2_RC=$?
tail -n 15 "${RUN2_LOG}"
if [ "${RUN2_RC}" -ne 0 ]; then
  echo ""
  echo "!!! 部署／docker build 失敗，以下是輸出末 30 行（完整紀錄：${RUN2_LOG} 與 /root/hermes-deploy.log）："
  tail -n 30 "${RUN2_LOG}"
  echo "!!! 已停止：未填 .env、未停用原生 gateway、未啟動容器。修好 build 問題後重跑本腳本即可。"
  exit 1
fi
note "部署腳本執行完成（完整紀錄：${RUN2_LOG}）。"

# --- (f) .env 秘密 -----------------------------------------------------------
step "填入 ${ENV_FILE} 的秘密欄位（貼上時不回顯，請勿把值貼到任何對話或文件）"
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

read_secret "請貼上 BRAIN_API_KEY（Kimi API 金鑰，留空＝跳過）："
if [ -n "${REPLY_VAL}" ]; then
  set_env "BRAIN_API_KEY" "${REPLY_VAL}" || fail "寫入 BRAIN_API_KEY 失敗。"
  note "BRAIN_API_KEY 已寫入（值不顯示）。"
else
  MISSING="${MISSING} BRAIN_API_KEY"
  warn "BRAIN_API_KEY 留空，跳過（列入結尾缺項）。"
fi
REPLY_VAL=""

read_secret "請貼上 TELEGRAM_BOT_TOKEN（BotFather 的 token，留空＝跳過）："
if [ -n "${REPLY_VAL}" ]; then
  set_env "TELEGRAM_BOT_TOKEN" "${REPLY_VAL}" || fail "寫入 TELEGRAM_BOT_TOKEN 失敗。"
  note "TELEGRAM_BOT_TOKEN 已寫入（值不顯示）。"
else
  MISSING="${MISSING} TELEGRAM_BOT_TOKEN"
  warn "TELEGRAM_BOT_TOKEN 留空，跳過（列入結尾缺項）。"
fi
REPLY_VAL=""

set_env "TELEGRAM_ALLOWED_USER_IDS" "${TG_USER_ID}" || fail "寫入 TELEGRAM_ALLOWED_USER_IDS 失敗。"
note "TELEGRAM_ALLOWED_USER_IDS 已寫入白名單（董事長本人）。"
chmod 600 "${ENV_FILE}" || warn "chmod 600 ${ENV_FILE} 失敗（不中止）。"

# --- (g) 停用原生 gateway ----------------------------------------------------
step "停用原生 hermes-gateway（避免與 Docker 版雙重 polling）"
if su - hermes -c 'systemctl --user disable --now hermes-gateway' 2>/dev/null; then
  note "原生 hermes-gateway 已停用並取消自啟。"
else
  warn "停用原生 gateway 失敗或該服務不存在（只警告，不中斷）。若原生版仍在運行，請日後手動停用，以免雙重 polling。"
fi

# --- (h) 啟動容器 ------------------------------------------------------------
step "啟動 Hermes 容器（docker compose up -d）"
(cd "${DEPLOY_DIR}" && docker compose up -d) || fail "docker compose up -d 失敗，請看上方輸出。"
sleep 10
(cd "${DEPLOY_DIR}" && docker compose ps) || warn "docker compose ps 失敗（不中止）。"
echo ""
echo "--- hermes 容器最近 20 行日誌 ---"
(cd "${DEPLOY_DIR}" && docker compose logs --tail=20 hermes) || warn "讀取 hermes 容器日誌失敗（不中止）。"

echo ""
if [ -n "${MISSING}" ]; then
  echo "！！ 缺項（.env 尚未填入）：${MISSING}"
  echo "！！ 補法：填入 ${ENV_FILE} 對應欄位後，執行 cd ${DEPLOY_DIR} && docker compose up -d 即可。"
fi
echo "==================================================================="
echo "HERMES 啟動完成"
echo "==================================================================="
