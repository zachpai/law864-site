#!/usr/bin/env bash
# =============================================================================
# Hermes Agent VPS 一鍵裝機腳本（裝機前段）
# 來源計畫：Hermes ＋ VPS ＋ Cloudflare Workers AI 接 Kimi 建置計畫（2026-12-29）
# 用法（以 root 在 VPS 主控台執行）：
#   curl -fsSL https://pailaw.tw/hermes-bootstrap.sh -o hermes-bootstrap.sh
#   bash hermes-bootstrap.sh
# 特性：
#   - idempotent：可重複執行，已完成的步驟會自動略過，不覆蓋既有設定與金鑰檔。
#   - 本腳本不含任何真實金鑰或權杖；Cloudflare token 欄位留空，裝完後人工填入。
#   - 每步印出進度；任一步失敗立即停止並印出失敗步驟。
# =============================================================================

set -euo pipefail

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
  echo "!!! 腳本已停止，請依上方訊息處理後重跑（可重複執行）。" >&2
  exit 1
}

note() { echo "    $1"; }

HERMES_USER="hermes"
HERMES_HOME="/home/hermes"
CF_ACCOUNT_ID="7f15e6ab9e50b775a230bbbc259be8af"

# 以 hermes 帳號執行指令的 helper（帶正確 HOME 與 user systemd 環境）
as_hermes() {
  local uid
  uid="$(id -u "${HERMES_USER}")"
  runuser -u "${HERMES_USER}" -- env \
    HOME="${HERMES_HOME}" \
    XDG_RUNTIME_DIR="/run/user/${uid}" \
    DBUS_SESSION_BUS_ADDRESS="unix:path=/run/user/${uid}/bus" \
    bash -lc "$1"
}

# -----------------------------------------------------------------------------
step "檢查執行身分（須為 root）"
[ "$(id -u)" -eq 0 ] || fail "請以 root 身分執行本腳本。"
note "目前身分：$(whoami)，系統：$(. /etc/os-release && echo "${PRETTY_NAME}")"

# -----------------------------------------------------------------------------
step "apt 更新與升級"
export DEBIAN_FRONTEND=noninteractive
apt-get update || fail "apt-get update 失敗。"
apt-get -y -o Dpkg::Options::="--force-confold" upgrade || fail "apt-get upgrade 失敗。"
note "apt 更新／升級完成。"

# -----------------------------------------------------------------------------
step "安裝必要套件"
apt-get install -y git curl xz-utils tar coreutils ufw python3 tmux ca-certificates \
  || fail "套件安裝失敗。"
note "已安裝：git、curl、xz-utils、tar、coreutils、ufw、python3、tmux、ca-certificates。"

# -----------------------------------------------------------------------------
step "防火牆設定（只開 SSH 22 埠）"
ufw default deny incoming  >/dev/null || fail "ufw default deny incoming 失敗。"
ufw default allow outgoing >/dev/null || fail "ufw default allow outgoing 失敗。"
ufw allow 22/tcp           >/dev/null || fail "ufw allow 22/tcp 失敗。"
ufw --force enable         >/dev/null || fail "ufw enable 失敗。"
note "ufw 已啟用：預設拒絕連入、只放行 22/tcp。管理介面不對外（見計畫資安要點）。"

# -----------------------------------------------------------------------------
step "建立專用帳號 ${HERMES_USER}（無 sudo、停用密碼登入）"
if id "${HERMES_USER}" >/dev/null 2>&1; then
  note "帳號 ${HERMES_USER} 已存在，略過建立。"
else
  adduser --disabled-password --gecos "" "${HERMES_USER}" || fail "建立帳號失敗。"
  note "帳號 ${HERMES_USER} 已建立。"
fi

# -----------------------------------------------------------------------------
step "建立 ~/.hermes 目錄結構與 .env 範本"
as_hermes 'mkdir -p ~/.hermes/skills' || fail "建立 ~/.hermes 目錄失敗。"
if as_hermes 'test -f ~/.hermes/.env'; then
  note "~/.hermes/.env 已存在，不覆蓋（保護已填入的金鑰）。"
else
  as_hermes "cat > ~/.hermes/.env <<'EOF'
# Hermes 金鑰檔（權限 600）。值只放這裡，不寫進任何其他檔案。
# Cloudflare Workers AI 專用 token（權限僅 Account -> Workers AI），建立後填入：
CLOUDFLARE_API_TOKEN=
CLOUDFLARE_ACCOUNT_ID=${CF_ACCOUNT_ID}
# 三腦架構備用欄位（需要時再填）：
# ANTHROPIC_API_KEY=
# GEMINI_API_KEY=
EOF" || fail "寫入 .env 範本失敗。"
  note ".env 範本已建立（token 欄位留空待填）。"
fi
as_hermes 'chmod 600 ~/.hermes/.env' || fail "設定 .env 權限 600 失敗。"
note "~/.hermes/.env 權限已設為 600。"

# -----------------------------------------------------------------------------
step "安裝 Hermes 本體（官方安裝腳本，先下載再執行）"
if as_hermes 'test -x ~/.local/bin/hermes || test -d ~/.hermes/hermes-agent'; then
  note "偵測到 Hermes 已安裝，略過安裝步驟。"
else
  as_hermes 'curl -fsSL https://hermes-agent.nousresearch.com/install.sh -o ~/install.sh' \
    || fail "下載 Hermes 官方安裝腳本失敗。"
  note "安裝腳本已下載至 ~/install.sh（未盲跑 pipe）。"
  as_hermes 'bash ~/install.sh --non-interactive --no-gateway-service' \
    || fail "Hermes 安裝腳本執行失敗。"
  note "Hermes 安裝完成。"
fi
# 安裝後自我檢測（此時 token 未填，doctor 若提醒缺金鑰屬正常，僅警告不中止）
as_hermes 'export PATH="$HOME/.local/bin:$PATH"; command -v hermes >/dev/null && hermes doctor || true' \
  || true

# -----------------------------------------------------------------------------
step "寫入 config.yaml 模型設定（Kimi via Cloudflare Workers AI）"
if as_hermes 'test -f ~/.hermes/config.yaml'; then
  note "~/.hermes/config.yaml 已存在，不覆蓋；請人工確認 model 段指向 Cloudflare Workers AI。"
else
  as_hermes "cat > ~/.hermes/config.yaml <<'EOF'
# Hermes 設定。欄位以 hermes setup 範本為準，本段為計畫定版的大腦指向。
model:
  provider: custom
  base_url: https://api.cloudflare.com/client/v4/accounts/${CF_ACCOUNT_ID}/ai/v1
  model: \"@cf/moonshotai/kimi-k2.6\"
  api_key_env: CLOUDFLARE_API_TOKEN
EOF" || fail "寫入 config.yaml 失敗。"
  note "config.yaml 已建立：主力模型 @cf/moonshotai/kimi-k2.6（備援 kimi-k2.5 可人工切換）。"
fi

# -----------------------------------------------------------------------------
step "設定 systemd 常駐（enable-linger＋gateway user service）"
loginctl enable-linger "${HERMES_USER}" || fail "loginctl enable-linger 失敗。"
note "linger 已啟用：user service 開機自啟、不隨登出停止。"
as_hermes 'export PATH="$HOME/.local/bin:$PATH"; hermes gateway install' \
  || fail "hermes gateway install 失敗。"
note "gateway systemd user unit 已安裝。"
if as_hermes "grep -Eq '^CLOUDFLARE_API_TOKEN=.+' ~/.hermes/.env"; then
  as_hermes 'export PATH="$HOME/.local/bin:$PATH"; hermes gateway start' \
    || fail "hermes gateway start 失敗。"
  as_hermes 'export PATH="$HOME/.local/bin:$PATH"; hermes gateway status' || true
  note "gateway 已啟動（token 已填）。"
else
  note "CLOUDFLARE_API_TOKEN 尚未填入，gateway 暫不啟動（這不是失敗，是待辦）。"
  note "填好 ~/.hermes/.env 後，以 hermes 帳號執行：hermes gateway start"
fi

# -----------------------------------------------------------------------------
step "SSH 加固（僅在已有 authorized_keys 時才停用密碼登入，避免鎖死）"
if [ -s /root/.ssh/authorized_keys ] || as_hermes 'test -s ~/.ssh/authorized_keys'; then
  SSHD_CFG="/etc/ssh/sshd_config.d/99-hermes-hardening.conf"
  cat > "${SSHD_CFG}" <<'EOF'
PasswordAuthentication no
PermitRootLogin no
EOF
  systemctl restart ssh || systemctl restart sshd || fail "重啟 SSH 服務失敗。"
  note "已寫入 ${SSHD_CFG}：禁止密碼登入、禁止 root 直接登入，SSH 服務已重啟。"
else
  note "尚未偵測到任何 authorized_keys，略過 SSH 加固（先裝好金鑰再啟用，避免把自己鎖在門外）。"
  note "Vultr 主控台（網頁主控台）不經 SSH，不受影響。"
fi

# =============================================================================
# 可選區塊（預設不啟用）：Tailscale——管理介面只走 Tailscale／SSH tunnel 的前置。
# 啟用方式：把下面整段的註解去掉後重跑，或日後人工執行。
# -----------------------------------------------------------------------------
# step "（可選）安裝 Tailscale"
# curl -fsSL https://tailscale.com/install.sh | sh || fail "Tailscale 安裝失敗。"
# note "Tailscale 已安裝，接著人工執行：tailscale up（依指示登入綁定）。"
# =============================================================================

echo ""
echo "==================================================================="
echo "裝機前段完成。後續人工待辦："
echo "  1. 建立 Cloudflare 專用 token（權限僅 Account -> Workers AI），"
echo "     填入 ${HERMES_HOME}/.hermes/.env 的 CLOUDFLARE_API_TOKEN。"
echo "  2. 以 hermes 帳號執行：hermes gateway start，並跑 hermes gateway status 確認。"
echo "  3. 依計畫做驗收：重開機自動復活／跨 session 記憶／排程自醒／大腦連通／外部埠掃描。"
echo "==================================================================="
