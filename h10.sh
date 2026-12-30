#!/usr/bin/env bash
# =============================================================================
# h10.sh — Hermes 手機連線改走官方同列首選：Cloudflare Tunnel + Nous OAuth
# （以 root 在 VPS 主控台執行；互動式，中途需董事長親自做兩個動作）
#
# 定案（董事長 2026-12-30 22:59 指示，取代 h9 的 Tailscale 方向）：
#   Tailscale 先前已被董事長要求刪除，改走 Nous 官方文件同列首選的
#   Cloudflare Tunnel——手機端不需安裝任何 App。先前兩條路都已作廢：
#   甲（App 以 SSH 密碼登入）——伺服器已照定案關閉 SSH 密碼登入，
#     App 實測報 "This SSH server doesn't allow password sign-in."；
#   乙（App 以 SSH 金鑰登入）——董事長私鑰隨 Termius 刪除遺失。
#   官方方式不需要 SSH 密碼、也不需要私鑰、手機不需裝 App：
#   gateway 的 webapp 維持綁在 127.0.0.1:9120，前面以 named
#   Cloudflare Tunnel 提供 https://hermes.pailaw.tw 入口，登入用
#   Nous Portal OAuth（官方強烈推薦、優於 basic 帳密）。App 端選
#   Direct、輸入 https://hermes.pailaw.tw（不加 port），App 會
#   自動改走 Browser 以 Nous 帳號登入。
#
# 官方依據（Nous Research 官方文件 hermesagent.com/docs，2026-12-30 查證）：
#   Mobile 頁："Keep webapp.host bound to loopback (127.0.0.1, port
#   9120) and front the gateway Webapp with Tailscale Serve or
#   Cloudflare Tunnel"；登入 "Authenticate with Nous Portal OAuth
#   (strongly recommended over basic username/password auth)"。
#   流程：Cloudflare Tunnel 建好並對外通 -> hermes auth add nous ->
#   hermes webapp register --public-url https://hermes.pailaw.tw ->
#   hermes webapp --host 127.0.0.1 --port 9120 --no-open ->
#   hermes gateway restart。
#   pailaw.tw 已於 2026-12-30 以 Cloudflare 連接器驗證為董事長帳號
#   （Theophil.pai@gmail.com's Account）內的 active zone。
#
# 本腳本不碰：sshd 設定、Hermes 的 model 設定（Kimi 已於 h7 切換
# 完成並驗證 PASS）、Docker。只做：裝 cloudflared（未裝才裝）、
# tunnel login、建 named tunnel、寫 ingress 設定、route dns、
# systemd service、hermes auth add nous、webapp register、
# webapp loopback 設定、gateway restart 與驗證。
#
# 董事長中途要做的兩個動作（腳本會停下來等，畫面有大字提示）：
#   1. STEP 3：cloudflared tunnel login 印出授權網址 -> 用手機
#      瀏覽器開該網址、以董事長的 Cloudflare 帳號授權並選 pailaw.tw。
#   2. STEP 8：hermes auth add nous 顯示 Nous Portal 登入指示 ->
#      用手機瀏覽器照指示登入並核准。
#
# 全程不印任何金鑰或密碼。任一步失敗即在該步安全停止並註明卡點，
# 不假裝成功。冪等：可重跑（已登入／已建立／已安裝會自動跳過）。
# 執行方式（root shell）：
#   curl -fsSL https://pailaw.tw/h10.sh -o /root/h10.sh && bash /root/h10.sh
#   或兩行短版：curl -O https://pailaw.tw/h10.sh ；bash h10.sh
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

banner() {
  echo ""
  echo "    ************************************************************"
  echo "    *** ACTION NEEDED: $1"
  echo "    ************************************************************"
  echo ""
}

HERMES_USER="hermes"
HERMES_HOME="/home/hermes"
NATIVE_DIR="${HERMES_HOME}/.hermes"

TUNNEL_NAME="hermes-vps"
TUNNEL_HOST="hermes.pailaw.tw"
PUBLIC_URL="https://hermes.pailaw.tw"
SERVICE_URL="http://127.0.0.1:9120"
CF_DIR="${HOME}/.cloudflared"
CONFIG="/etc/cloudflared/config.yml"

# 以 hermes 帳號執行指令的 helper（帶正確 HOME 與 user systemd 環境，
# 照 hermes-bootstrap.sh／h7.sh 已驗證寫法，逐字沿用）。
as_hermes() {
  local uid
  uid="$(id -u "${HERMES_USER}")"
  runuser -u "${HERMES_USER}" -- env \
    HOME="${HERMES_HOME}" \
    XDG_RUNTIME_DIR="/run/user/${uid}" \
    DBUS_SESSION_BUS_ADDRESS="unix:path=/run/user/${uid}/bus" \
    bash -lc "$1"
}

TUNNEL_ID=""
CRED_FILE=""
DNS_OK="no"
DNS_HOW="not done"
CONN_OK="no"
SVC_ACTIVE="unknown"
NOUS_OK="no"
GW_RUNNING="not confirmed"
WEBAPP_OK=0
URL_CODE=""
URL_OK="no"

# --- 前置檢查 ---------------------------------------------------------------
step "Pre-checks (root, interactive TTY, native Hermes, gateway usable)"
[ "$(id -u)" -eq 0 ] || fail "Run as root (current: $(whoami))."
if [ ! -t 0 ]; then
  fail "stdin is not a TTY; steps 3 and 8 are interactive (Cloudflare authorization, Nous sign-in). Run this script directly in the console, not via a pipe."
fi
id "${HERMES_USER}" >/dev/null 2>&1 || fail "User ${HERMES_USER} does not exist on this VPS."
[ -d "${NATIVE_DIR}" ] || fail "${NATIVE_DIR} not found; native Hermes does not appear to be installed."
GW_PRE="$(as_hermes 'export PATH="$HOME/.local/bin:$PATH"; hermes gateway status' 2>&1)" \
  || fail "hermes gateway status failed to run; native gateway not usable. Fix the native Hermes install first, then re-run."
printf '%s\n' "${GW_PRE}"
note "root OK; interactive TTY OK; native Hermes found; gateway status command OK."

# --- 安裝 cloudflared（未裝才裝，官方套件） -----------------------------------
step "Install cloudflared (official package; skipped if already installed)"
if command -v cloudflared >/dev/null 2>&1; then
  note "cloudflared already installed: $(cloudflared --version 2>/dev/null | head -n 1)"
else
  case "$(uname -m)" in
    x86_64)        CF_ARCH="amd64" ;;
    aarch64|arm64) CF_ARCH="arm64" ;;
    *) fail "Unsupported CPU architecture: $(uname -m). Install cloudflared manually, then re-run." ;;
  esac
  note "Downloading the official cloudflared .deb (linux-${CF_ARCH}) from Cloudflare's GitHub releases ..."
  curl -fsSL -o /tmp/cloudflared.deb \
    "https://github.com/cloudflare/cloudflared/releases/latest/download/cloudflared-linux-${CF_ARCH}.deb" \
    || fail "cloudflared .deb download failed."
  dpkg -i /tmp/cloudflared.deb \
    || fail "dpkg -i cloudflared.deb failed (see output above)."
  command -v cloudflared >/dev/null 2>&1 \
    || fail "cloudflared command still not found after install."
  note "Installed: $(cloudflared --version 2>/dev/null | head -n 1)"
fi

# --- cloudflared tunnel login（互動授權） ---------------------------------------
step "cloudflared tunnel login (interactive Cloudflare authorization)"
if [ -f "${CF_DIR}/cert.pem" ]; then
  note "Cloudflare login certificate already present (${CF_DIR}/cert.pem); login skipped."
else
  banner "open the URL shown below in your phone browser, sign in with YOUR Cloudflare account, and select the domain pailaw.tw to authorize"
  cloudflared tunnel login \
    || fail "cloudflared tunnel login did not complete. Finish the authorization in the browser, then re-run."
  [ -f "${CF_DIR}/cert.pem" ] \
    || fail "cert.pem not found in ${CF_DIR} after login; authorization did not finish. Re-run and complete it."
  note "tunnel login: OK (cert.pem present)"
fi

# --- 建立 named tunnel（已存在則跳過） -------------------------------------------
step "Create named tunnel ${TUNNEL_NAME} (skipped if it already exists)"
LIST_OUT="$(cloudflared tunnel list 2>&1)" || LIST_OUT=""
printf '%s\n' "${LIST_OUT}"
if printf '%s' "${LIST_OUT}" | grep -q "${TUNNEL_NAME}"; then
  note "Tunnel ${TUNNEL_NAME} already exists; create skipped."
else
  cloudflared tunnel create "${TUNNEL_NAME}" \
    || fail "cloudflared tunnel create ${TUNNEL_NAME} failed (see output above)."
  note "tunnel create: OK"
  LIST_OUT="$(cloudflared tunnel list 2>&1)" || LIST_OUT=""
  printf '%s\n' "${LIST_OUT}"
fi
TUNNEL_ID="$(printf '%s' "${LIST_OUT}" | awk -v n="${TUNNEL_NAME}" '$2==n {print $1; exit}')"
if [ -z "${TUNNEL_ID}" ]; then
  # 退回：CF_DIR 內恰好只有一份 tunnel 憑證 json 時，以其檔名為 ID。
  JSON_COUNT=0
  for f in "${CF_DIR}"/*.json; do
    [ -f "$f" ] || continue
    JSON_COUNT=$((JSON_COUNT + 1))
    TUNNEL_ID="$(basename "$f" .json)"
  done
  [ "${JSON_COUNT}" -eq 1 ] || TUNNEL_ID=""
fi
[ -n "${TUNNEL_ID}" ] \
  || fail "Could not determine the tunnel ID for ${TUNNEL_NAME} from 'cloudflared tunnel list'. See the list output above, fix, and re-run."
CRED_FILE="${CF_DIR}/${TUNNEL_ID}.json"
[ -f "${CRED_FILE}" ] \
  || fail "Tunnel credentials file ${CRED_FILE} not found. The tunnel may have been created under a different login home; fix and re-run."
note "Tunnel ID: ${TUNNEL_ID}"
note "Credentials file: ${CRED_FILE}"

# --- 寫 ingress 設定 -------------------------------------------------------------
step "Write ${CONFIG} (ingress: ${TUNNEL_HOST} -> ${SERVICE_URL}, everything else 404)"
mkdir -p "$(dirname "${CONFIG}")" || fail "Cannot create $(dirname "${CONFIG}")."
cat > "${CONFIG}" <<EOF
tunnel: ${TUNNEL_ID}
credentials-file: ${CRED_FILE}

ingress:
  - hostname: ${TUNNEL_HOST}
    service: ${SERVICE_URL}
  - service: http_status:404
EOF
echo "--- ${CONFIG} ---"
cat "${CONFIG}"
echo "--- end of config ---"
if cloudflared tunnel --config "${CONFIG}" ingress validate >/dev/null 2>&1; then
  note "ingress validate: OK"
else
  warn "ingress validate did not pass or is unsupported in this cloudflared version; the live tunnel + public-URL checks below are the decisive tests."
fi

# --- route dns -------------------------------------------------------------------
step "Route DNS: ${TUNNEL_HOST} -> ${TUNNEL_ID}.cfargotunnel.com"
DNS_OUT="$(cloudflared tunnel route dns "${TUNNEL_NAME}" "${TUNNEL_HOST}" 2>&1)" && DNS_RC=0 || DNS_RC=$?
printf '%s\n' "${DNS_OUT}"
if [ "${DNS_RC}" -eq 0 ]; then
  DNS_OK="yes"
  DNS_HOW="created by route dns"
else
  warn "route dns failed; checking whether ${TUNNEL_HOST} already resolves ..."
  RESOLVED=""
  for _i in 1 2 3; do
    if getent hosts "${TUNNEL_HOST}" >/dev/null 2>&1; then RESOLVED="yes"; break; fi
    sleep 5
  done
  if [ -n "${RESOLVED}" ]; then
    DNS_OK="yes"
    DNS_HOW="record already existed; hostname resolves"
    note "DNS record already in place and resolving; continuing."
  else
    fail "route dns failed and ${TUNNEL_HOST} does not resolve. Fix the DNS record in the Cloudflare dashboard (CNAME ${TUNNEL_HOST} -> ${TUNNEL_ID}.cfargotunnel.com), then re-run."
  fi
fi
note "DNS: ${DNS_HOW}"

# --- systemd service（開機自啟）＋ tunnel 連線確認 ---------------------------------
step "Install and start the cloudflared systemd service (starts on boot); check tunnel connection"
if systemctl cat cloudflared >/dev/null 2>&1; then
  note "cloudflared.service already installed; restarting to pick up the config."
  systemctl restart cloudflared || fail "systemctl restart cloudflared failed."
else
  cloudflared service install \
    || fail "cloudflared service install failed (see output above)."
  note "cloudflared service installed."
fi
systemctl enable cloudflared >/dev/null 2>&1 || true
systemctl start cloudflared >/dev/null 2>&1 || true
sleep 3
SVC_ACTIVE="$(systemctl is-active cloudflared 2>/dev/null)" || SVC_ACTIVE="unknown"
SVC_ENABLED="$(systemctl is-enabled cloudflared 2>/dev/null)" || SVC_ENABLED="unknown"
note "service: active=${SVC_ACTIVE} enabled=${SVC_ENABLED}"
if [ "${SVC_ACTIVE}" != "active" ]; then
  systemctl status cloudflared --no-pager 2>&1 | head -n 15
  fail "cloudflared service is not active (see status above)."
fi
INFO_OUT=""
for _i in 1 2 3 4 5 6; do
  INFO_OUT="$(cloudflared tunnel info "${TUNNEL_NAME}" 2>&1)" || INFO_OUT=""
  if printf '%s' "${INFO_OUT}" | grep -qi 'connector'; then CONN_OK="yes"; break; fi
  sleep 5
done
printf '%s\n' "${INFO_OUT}"
if [ "${CONN_OK}" = "yes" ]; then
  note "tunnel connector online."
else
  warn "no connector seen in 'tunnel info' yet; the public-URL check at the end is the decisive test."
fi

# --- hermes auth add nous（互動登入） ----------------------------------------------
step "hermes auth add nous (interactive Nous Portal sign-in)"
banner "follow the sign-in shown below (Nous Portal), approve in your phone browser"
if as_hermes 'export PATH="$HOME/.local/bin:$PATH"; hermes auth add nous'; then
  NOUS_OK="yes"
  note "hermes auth add nous: OK"
else
  fail "hermes auth add nous failed (non-zero exit; see its output above). Nothing was faked; complete the Nous sign-in, then re-run."
fi

# --- webapp register + loopback + gateway restart -----------------------------------
step "Register public URL, pin webapp to loopback, restart gateway"
as_hermes "export PATH=\"\$HOME/.local/bin:\$PATH\"; hermes webapp register --public-url ${PUBLIC_URL}" \
  || fail "hermes webapp register --public-url ${PUBLIC_URL} failed (see output above)."
note "webapp register: OK (${PUBLIC_URL})"
as_hermes 'export PATH="$HOME/.local/bin:$PATH"; hermes webapp --host 127.0.0.1 --port 9120 --no-open' \
  || fail "hermes webapp --host 127.0.0.1 --port 9120 --no-open failed (see output above)."
note "webapp bound to 127.0.0.1:9120 (loopback only): OK"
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
GW_OUT="$(as_hermes 'export PATH="$HOME/.local/bin:$PATH"; hermes gateway status' 2>&1)" || true
printf '%s\n' "${GW_OUT}"
if printf '%s' "${GW_OUT}" | grep -qi 'running'; then
  GW_RUNNING="running"
fi

# --- 驗證 ---------------------------------------------------------------------------
step "Verify: webapp port 9120 listening; public URL answering through the tunnel"
for _i in 1 2 3 4 5 6; do
  if ss -tln 2>/dev/null | grep -Eq ':9120[[:space:]]'; then WEBAPP_OK=1; break; fi
  sleep 5
done
if [ "${WEBAPP_OK}" -eq 1 ]; then
  echo "CHECK webapp-9120: LISTENING"
else
  echo "CHECK webapp-9120: NOT LISTENING"
fi
# 公開網址實測：530 是 Cloudflare 表示 tunnel 未連上，重試等它連上；
# 其餘任何 HTTP 回應都表示請求已穿過 tunnel 到達 gateway，照實記錄。
for _i in 1 2 3 4 5 6; do
  RESP_LINE="$(curl -sI --max-time 20 "${PUBLIC_URL}" 2>/dev/null | head -n 1 | tr -d '\r')"
  URL_CODE="$(printf '%s' "${RESP_LINE}" | awk '{print $2}')"
  if [ -n "${URL_CODE}" ] && [ "${URL_CODE}" != "530" ]; then break; fi
  sleep 10
done
[ -n "${URL_CODE}" ] || URL_CODE="none"
echo "CHECK public-url: ${PUBLIC_URL} -> HTTP ${URL_CODE}"
case "${URL_CODE}" in
  200|301|302|303|307|308|401|403) URL_OK="yes" ;;
  *) URL_OK="no" ;;
esac

echo ""
echo "==================== H10 SUMMARY ===================="
if [ "${URL_OK}" = "yes" ]; then
  echo "TUNNEL:         ${TUNNEL_NAME} (${TUNNEL_ID}) connected; public URL answering"
elif [ "${CONN_OK}" = "yes" ]; then
  echo "TUNNEL:         ${TUNNEL_NAME} (${TUNNEL_ID}) connector online; public URL NOT answering (HTTP ${URL_CODE})"
else
  echo "TUNNEL:         ${TUNNEL_NAME} (${TUNNEL_ID}) NOT CONNECTED"
fi
echo "DNS:            ${TUNNEL_HOST} -> ${TUNNEL_ID}.cfargotunnel.com (${DNS_HOW})"
echo "PUBLIC_URL:     ${PUBLIC_URL} (HTTP ${URL_CODE})"
if [ "${NOUS_OK}" = "yes" ]; then
  echo "NOUS AUTH:      OK (hermes auth add nous completed)"
else
  echo "NOUS AUTH:      NOT COMPLETED"
fi
if [ "${WEBAPP_OK}" -eq 1 ]; then
  echo "GATEWAY:        ${GW_RUNNING}; webapp 9120 LISTENING"
else
  echo "GATEWAY:        ${GW_RUNNING}; webapp 9120 NOT LISTENING"
fi
echo "APP URL: ${PUBLIC_URL}"
echo "===================================================="
echo "In the Hermes app: choose Direct, enter the APP URL above"
echo "(no port number), and sign in with your Nous account."
if [ "${DNS_OK}" = "yes" ] && [ "${NOUS_OK}" = "yes" ] && [ "${WEBAPP_OK}" -eq 1 ] && [ "${URL_OK}" = "yes" ]; then
  echo "H10 DONE"
else
  echo "!!! H10 finished with FAILED checks above; fix the cause and re-run." >&2
  exit 1
fi
