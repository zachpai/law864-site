#!/usr/bin/env bash
# =============================================================================
# Hermes 部署腳本 v2（2026-12-30 定案架構）
# 依據：董事長 2026-12-30 新約束重新決議（五位董事全數贊成新方向）＋主席彙整定案
#   - 總價 ≤ NT$650/月（VPS＋大腦合計）
#   - 單一 VPS＋單一大腦供應「直連」：拿掉 LiteLLM／OpenRouter 中間層
#   - 大腦只在 .env 以三行設定：BRAIN_BASE_URL／BRAIN_API_KEY／BRAIN_MODEL
#     （人選 Claude Haiku 級／DeepSeek Flash／Kimi Flash 尚在董事會表決，先留空）
#   - 整套 Docker Compose 打包在單一資料夾 hermes/，一鍵轉移＝搬資料夾後 up -d
#   - SSH 只准金鑰、停用密碼（安全閘門沿用永久方案草案邏輯）
#   - Telegram bot：long polling（不用 webhook）、只准董事長 User ID 白名單
# 用法（以 root 在 VPS 上執行；腳本可重複執行，不覆蓋既有 .env 與 data/）：
#   cd <hermes-build 目錄> && bash hermes-deploy-v2.sh
#   套件來源預設為同目錄下的 hermes/ 資料夾，可用 PACKAGE_DIR 環境變數覆寫。
# 本腳本不含任何 API 金鑰或 bot token；一律裝完後人工填入 /opt/hermes/.env。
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
warn() { echo "    !! 警告：$1"; }

DEPLOY_DIR="/opt/hermes"
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
PACKAGE_DIR="${PACKAGE_DIR:-${SCRIPT_DIR}/hermes}"
BACKUP_DIR="/root/hermes-deploy-backup-$(date +%Y%m%d)"
SSHD_DIR="/etc/ssh/sshd_config.d"
# 用 00- 開頭搶第一順位：sshd 對多數選項採「第一個取得的值生效」，
# 舊草案的 99-hermes.conf 會被 60-cloudimg-settings.conf 等前順位檔案壓過，
# 這正是現機 99-hardening／99-app／60-cloudimg 三檔打架的根源。v2 一律以本檔為準。
SSHD_CFG="${SSHD_DIR}/00-hermes.conf"
HOST_USER="hermes"
HOST_HOME="/home/hermes"

# --- 金鑰 ---------------------------------------------------------------------
# 董事長 iPhone（Termius 產生）公開金鑰：執行前把下面整行換成實際公鑰再跑。
# 未填（仍是佔位字串）時本腳本會略過此把並警告，不會因此中止；
# 但 authorized_keys 至少要有一把有效金鑰（Muse 備援已內建），否則絕不停用密碼。
CHAIRMAN_PUBKEY="ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIHcctaf9wcqdb94kQfSKhynMmPbCJa62qOSEpo/Guz6J chairman-termius"
# Muse 本機備援公開金鑰（~/.ssh/id_ed25519.pub，沿用永久方案草案，2026-12-30 讀取）：
MUSE_PUBKEY="ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIIDaFV6LQaXjYCbiSurbaJFC4V8sOS2QffoF771X/YXV hatch"

# -----------------------------------------------------------------------------
step "檢查執行身分與套件來源"
[ "$(id -u)" -eq 0 ] || fail "請以 root 身分執行本腳本。"
[ -f "${PACKAGE_DIR}/docker-compose.yml" ] || fail "找不到套件：${PACKAGE_DIR}/docker-compose.yml（請確認 PACKAGE_DIR）。"
[ -f "${PACKAGE_DIR}/.env.example" ] || fail "找不到套件：${PACKAGE_DIR}/.env.example。"
note "目前身分：$(whoami)，系統：$(. /etc/os-release && echo "${PRETTY_NAME}")"
note "套件來源：${PACKAGE_DIR}；部署目標：${DEPLOY_DIR}"

# -----------------------------------------------------------------------------
step "備份現有 sshd 設定與既有部署至 ${BACKUP_DIR}"
mkdir -p "${BACKUP_DIR}"
[ -f /etc/ssh/sshd_config ] && cp -a /etc/ssh/sshd_config "${BACKUP_DIR}/"
cp -a "${SSHD_DIR}" "${BACKUP_DIR}/sshd_config.d" 2>/dev/null || true
if [ -d "${DEPLOY_DIR}" ]; then
  tar czf "${BACKUP_DIR}/opt-hermes-before.tar.gz" -C /opt hermes 2>/dev/null || true
  note "既有 ${DEPLOY_DIR} 已打包備份（.env 與 data/ 均在內，回復用）。"
fi
note "備份完成：${BACKUP_DIR}"

# -----------------------------------------------------------------------------
step "確保主機帳號 ${HOST_USER} 存在（金鑰登入＋docker 操作用，無 sudo）"
if id "${HOST_USER}" >/dev/null 2>&1; then
  note "帳號 ${HOST_USER} 已存在，略過建立。"
else
  adduser --disabled-password --gecos "" "${HOST_USER}" || fail "建立帳號 ${HOST_USER} 失敗。"
  note "帳號 ${HOST_USER} 已建立（停用密碼，僅金鑰登入）。"
fi

# -----------------------------------------------------------------------------
step "建立 ${HOST_USER} 的 authorized_keys（雙金鑰）"
install -d -m 700 -o "${HOST_USER}" -g "${HOST_USER}" "${HOST_HOME}/.ssh" || fail "建立 ~/.ssh 失敗。"
touch "${HOST_HOME}/.ssh/authorized_keys"
chmod 600 "${HOST_HOME}/.ssh/authorized_keys"
chown "${HOST_USER}:${HOST_USER}" "${HOST_HOME}/.ssh/authorized_keys"
KEY_COUNT=0
add_key() {
  local key="$1" label="$2"
  if grep -qF "${key}" "${HOST_HOME}/.ssh/authorized_keys"; then
    note "${label}：已存在，略過。"
  else
    echo "${key}" >> "${HOST_HOME}/.ssh/authorized_keys" || fail "寫入 ${label} 失敗。"
    note "${label}：已寫入 authorized_keys。"
  fi
  KEY_COUNT=$((KEY_COUNT + 1))
}
if [ "${CHAIRMAN_PUBKEY}" = "CHAIRMAN_PUBKEY_PLACEHOLDER" ]; then
  warn "董事長金鑰尚未填入（CHAIRMAN_PUBKEY 仍是佔位字串），本次略過。"
  warn "拿到董事長 Termius 公鑰後，填入本腳本重跑即可補上（冪等，不影響其他步驟）。"
else
  add_key "${CHAIRMAN_PUBKEY}" "董事長 iPhone 金鑰"
fi
add_key "${MUSE_PUBKEY}" "Muse 備援金鑰"
# === 安全閘門（沿用草案）：authorized_keys 為空絕不停用密碼登入 ===
[ -s "${HOST_HOME}/.ssh/authorized_keys" ] \
  || fail "authorized_keys 為空，中止——不得在無金鑰狀態下停用密碼登入。"
note "authorized_keys 就緒（本次確認 ${KEY_COUNT} 把金鑰）。"

# -----------------------------------------------------------------------------
step "合併 sshd 設定為單一檔案 ${SSHD_CFG}（只准金鑰、停用密碼）"
# 舊的衝突來源全數移入備份目錄停用，只留本檔說話（且檔名 00- 搶第一順位）。
for old in 60-cloudimg-settings.conf 99-hermes-hardening.conf 99-hermes-app.conf 99-hermes.conf; do
  if [ -f "${SSHD_DIR}/${old}" ]; then
    mv "${SSHD_DIR}/${old}" "${BACKUP_DIR}/${old}.disabled"
    note "舊設定 ${old} 已移至備份目錄停用。"
  fi
done
cat > "${SSHD_CFG}" <<'EOF'
# Hermes 定案（2026-12-30）：只准金鑰、全面停用密碼。逃生路徑＝主機商主控台＋備援金鑰。
PubkeyAuthentication yes
PasswordAuthentication no
KbdInteractiveAuthentication no
PermitRootLogin no
X11Forwarding no
EOF
note "已寫入 ${SSHD_CFG}。"

# -----------------------------------------------------------------------------
step "驗證 sshd 設定（sshd -t）"
sshd -t || fail "sshd -t 驗證失敗，設定未生效，請依上方錯誤訊息處理（備份在 ${BACKUP_DIR}）。"
note "sshd -t 通過。"

# -----------------------------------------------------------------------------
step "reload SSH 服務"
systemctl reload ssh || systemctl reload sshd || fail "reload SSH 服務失敗。"
note "SSH 已 reload（既有連線不中斷）。"
warn "重要：請另開一個新連線、以金鑰登入 ${HOST_USER} 驗通後，才關閉目前的舊連線。"

# -----------------------------------------------------------------------------
step "安裝 Docker（已安裝則略過）並設開機自啟"
if command -v docker >/dev/null 2>&1 && docker compose version >/dev/null 2>&1; then
  note "Docker 與 Compose plugin 已就緒：$(docker --version)"
else
  curl -fsSL https://get.docker.com -o /tmp/get-docker.sh || fail "下載 Docker 安裝腳本失敗。"
  sh /tmp/get-docker.sh || fail "Docker 安裝失敗。"
  note "Docker 已安裝：$(docker --version)"
fi
systemctl enable --now docker || fail "啟用 docker 服務失敗。"
usermod -aG docker "${HOST_USER}" || warn "把 ${HOST_USER} 加入 docker 群組失敗（不中止，日後手動補）。"
note "docker 服務已啟用；${HOST_USER} 可用 docker 群組操作 Compose（免 sudo）。"

# -----------------------------------------------------------------------------
step "部署套件至 ${DEPLOY_DIR}（保留既有 .env 與 data/）"
mkdir -p "${DEPLOY_DIR}"
for f in docker-compose.yml Dockerfile entrypoint.sh backup.sh restore.sh .env.example; do
  cp -a "${PACKAGE_DIR}/${f}" "${DEPLOY_DIR}/${f}" || fail "複製 ${f} 失敗。"
done
mkdir -p "${DEPLOY_DIR}/usage-guard"
cp -a "${PACKAGE_DIR}/usage-guard/guard.py" "${DEPLOY_DIR}/usage-guard/guard.py" || fail "複製 usage-guard/guard.py 失敗。"
chmod +x "${DEPLOY_DIR}/entrypoint.sh" "${DEPLOY_DIR}/backup.sh" "${DEPLOY_DIR}/restore.sh"
mkdir -p "${DEPLOY_DIR}/data"
# 容器內 hermes 使用者為 uid 1000（Dockerfile 第一個一般使用者）；data 須歸其所有。
chown -R 1000:1000 "${DEPLOY_DIR}/data" || warn "chown data/ 失敗（不中止，啟動前請手動確認權限）。"
note "套件檔案已就位；既有 .env 與 data/ 內容未被覆蓋。"

# -----------------------------------------------------------------------------
step "準備 ${DEPLOY_DIR}/.env（不存在才從範本建立，絕不覆蓋）"
if [ -f "${DEPLOY_DIR}/.env" ]; then
  note ".env 已存在，不動（新範本在 .env.example，自行比對新增欄位）。"
else
  cp -a "${DEPLOY_DIR}/.env.example" "${DEPLOY_DIR}/.env" || fail "建立 .env 失敗。"
  note ".env 已由範本建立，請依 README 填入大腦三行與 Telegram 欄位。"
fi
chmod 600 "${DEPLOY_DIR}/.env"
MISSING=""
for var in BRAIN_BASE_URL BRAIN_API_KEY BRAIN_MODEL TELEGRAM_BOT_TOKEN TELEGRAM_ALLOWED_USER_IDS; do
  if ! grep -Eq "^${var}=.+" "${DEPLOY_DIR}/.env"; then
    MISSING="${MISSING} ${var}"
  fi
done
if [ -n "${MISSING}" ]; then
  warn ".env 尚未填妥：${MISSING}（大腦人選待董事會決議、bot token 待 BotFather 建立，屬預期待辦）。"
fi

# -----------------------------------------------------------------------------
step "build 容器映像（docker compose build）"
(cd "${DEPLOY_DIR}" && docker compose build) || fail "docker compose build 失敗，請看上方輸出。"
note "映像 build 完成。"

# -----------------------------------------------------------------------------
if [ -n "${MISSING}" ]; then
  echo ""
  echo "==================================================================="
  echo "部署完成但「未啟動」：.env 缺欄位${MISSING}。"
  echo "填妥 ${DEPLOY_DIR}/.env 後，以 root 或 ${HOST_USER} 執行："
  echo "  cd ${DEPLOY_DIR} && docker compose up -d"
  echo "其餘待辦與驗收清單見 README-施工步驟.md。"
  echo "==================================================================="
  exit 0
fi

step "停用原生 gateway 服務（路徑甲：舊 Vultr 機避免與容器雙重 long polling）"
if runuser -u "${HOST_USER}" -- systemctl --user is-active hermes-gateway >/dev/null 2>&1; then
  runuser -u "${HOST_USER}" -- systemctl --user disable --now hermes-gateway || warn "停用原生 hermes-gateway 失敗，請手動處理以免雙重 polling。"
  note "原生 hermes-gateway 已停用並取消自啟（改由容器接手 Telegram polling）。"
else
  note "原生 hermes-gateway 未在運行，略過。"
fi

step "啟動 Hermes 容器組（docker compose up -d）"
(cd "${DEPLOY_DIR}" && docker compose up -d) || fail "docker compose up -d 失敗，請看上方輸出。"
sleep 5
(cd "${DEPLOY_DIR}" && docker compose ps) || true
note "容器狀態如上。日誌：cd ${DEPLOY_DIR} && docker compose logs -f hermes"

step "防火牆（ufw：只開 SSH 22，其餘入站預設拒絕）"
if command -v ufw >/dev/null 2>&1; then
  ufw allow 22/tcp >/dev/null 2>&1 || warn "ufw allow 22 失敗（不中止）。"
  ufw default deny incoming >/dev/null 2>&1 || true
  ufw --force enable >/dev/null 2>&1 || warn "ufw enable 失敗（不中止），請手動確認防火牆狀態。"
  note "ufw 已設定：僅 22/tcp 入站開放。gateway 與管理介面不對外（僅容器內與 localhost）。"
else
  warn "本機無 ufw，略過防火牆步驟；請確認主機商防火牆僅開放 22。"
fi

# =============================================================================
echo ""
echo "==================================================================="
echo "部署腳本 v2 執行完畢。驗收清單（全過才算上線，詳見 README-施工步驟.md）："
echo "  1. 金鑰連通：新連線以 ${HOST_USER}＋金鑰登入成功；密碼登入應被拒絕。"
echo "  2. TG 收發：董事長 TG 對 bot 發訊息有回覆；非白名單帳號發訊息應無回應。"
echo "  3. 大腦連通：問一個問題有正常回覆；到供應商後台確認用量有增加。"
echo "  4. 重開機復活：reboot 後不登入，TG 發訊息仍有回覆。"
echo "  5. 用量計數：data/usage-guard/state.json 持續更新；暫調低警示值實測通知。"
echo "  6. 備份還原：跑一次 backup.sh，於暫存目錄 restore.sh 解開驗證可 up。"
echo "==================================================================="
