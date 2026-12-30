#!/usr/bin/env bash
# =============================================================================
# h12.sh — Hermes 收尾：Nous OAuth 註冊 + webapp 公開網址註冊 + gateway 重啟驗證
# （以 root 在 VPS 主控台執行；互動式，中途需董事長親自做一個動作）
#
# 定案（2026-12-30 深夜，取代 h10／h11 的 tunnel 段落）：
#   Cloudflare Tunnel 改由董事長在 Cloudflare 後台（Zero Trust）親手
#   建立 remotely-managed tunnel 並以安裝指令完成連通
#   （hermes.pailaw.tw -> http://127.0.0.1:9120）。h10／h11 的
#   cloudflared tunnel login 憑證路線在 VPS 上連續兩輪失敗
#   （ERR Failed to write the certificate / Failed to fetch
#   resource——VPS 連不上 login.cloudflareaccess.org），全部作廢。
#   本腳本只接手後半段：hermes auth add nous（Nous Portal OAuth
#   登入）-> hermes webapp register --public-url
#   https://hermes.pailaw.tw -> webapp 綁 127.0.0.1:9120 ->
#   gateway restart -> 驗證 9120 與公開網址。
#
# 官方依據（Nous Research 官方文件 hermesagent.com/docs，2026-12-30
# 查證）：gateway 的 webapp 綁 loopback 9120、前面以 Cloudflare
# Tunnel 提供 https 入口、登入用 Nous Portal OAuth（官方強烈推薦、
# 優於 basic 帳密）。流程：tunnel 對外通 -> hermes auth add nous ->
# hermes webapp register --public-url https://hermes.pailaw.tw ->
# hermes webapp --host 127.0.0.1 --port 9120 --no-open ->
# hermes gateway restart。App 端選 Direct、輸入
# https://hermes.pailaw.tw（不加 port），自動改走 Browser 以
# Nous 帳號登入。
#
# 本腳本不碰：sshd 設定、Hermes 的 model 設定（Kimi 已於 h7 切換
# 完成並驗證 PASS）、cloudflared 與任何 tunnel 設定（隧道由董事長
# 在後台管理）、Docker。
#
# 董事長中途要做的一個動作（腳本會停下來等，畫面有大字提示）：
#   STEP 2：hermes auth add nous 顯示 Nous Portal 登入指示 ->
#   用手機瀏覽器照指示登入並核准；若畫面出現長網址或代碼，
#   截圖傳給 Muse 處理。
#
# 全程不印任何金鑰或密碼。任一步失敗即在該步安全停止並註明卡點，
# 不假裝成功（公開網址未通時 SUMMARY 照實標示並以非零退出）。
# 冪等：可重跑（已註冊／已登入會由 hermes 指令本身回報）。
# 執行方式（root shell，兩行短版）：
#   curl -O https://pailaw.tw/h12.sh
#   bash h12.sh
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

TUNNEL_HOST="hermes.pailaw.tw"
PUBLIC_URL="https://hermes.pailaw.tw"

# 以 hermes 帳號執行指令的 helper（帶正確 HOME 與 user systemd 環境，
# 照 hermes-bootstrap.sh／h7.sh／h10.sh 已驗證寫法，逐字沿用）。
as_hermes() {
  local uid
  uid="$(id -u "${HERMES_USER}")"
  runuser -u "${HERMES_USER}" -- env \
    HOME="${HERMES_HOME}" \
    XDG_RUNTIME_DIR="/run/user/${uid}" \
    DBUS_SESSION_BUS_ADDRESS="unix:path=/run/user/${uid}/bus" \
    bash -lc "$1"
}

NOUS_OK="no"
REGISTER_OK="no"
GW_RUNNING="not confirmed"
WEBAPP_OK=0
PRE_CODE=""
URL_CODE=""
URL_OK="no"

# 取公開網址目前的 HTTP 狀態碼（連不上回傳空字串）；只取狀態列首行，
# 並去掉 CR（h10 實測：回應首行帶 \r 會讓狀態碼比對失敗）。
fetch_url_code() {
  local line
  line="$(curl -sI --max-time 20 "${PUBLIC_URL}" 2>/dev/null | head -n 1 | tr -d '\r')"
  printf '%s' "${line}" | awk '{print $2}'
}

# --- 前置檢查 ---------------------------------------------------------------
step "Pre-checks (root, interactive TTY, native Hermes, gateway usable; public URL recorded only)"
[ "$(id -u)" -eq 0 ] || fail "Run as root (current: $(whoami))."
if [ ! -t 0 ]; then
  fail "stdin is not a TTY; step 2 is interactive (Nous sign-in). Run this script directly in the console, not via a pipe."
fi
id "${HERMES_USER}" >/dev/null 2>&1 || fail "User ${HERMES_USER} does not exist on this VPS."
[ -d "${NATIVE_DIR}" ] || fail "${NATIVE_DIR} not found; native Hermes does not appear to be installed."
GW_PRE="$(as_hermes 'export PATH="$HOME/.local/bin:$PATH"; hermes gateway status' 2>&1)" \
  || fail "hermes gateway status failed to run; native gateway not usable. Fix the native Hermes install first, then re-run."
printf '%s\n' "${GW_PRE}"
note "root OK; interactive TTY OK; native Hermes found; gateway status command OK."
# 公開網址連通性僅作記錄：隧道由董事長在 Cloudflare 後台建置中，
# 此刻未通不擋路，最終以 STEP 6 實測為準。
PRE_CODE="$(fetch_url_code)"
[ -n "${PRE_CODE}" ] || PRE_CODE="none"
note "public URL pre-check (record only, not blocking): ${PUBLIC_URL} -> HTTP ${PRE_CODE}"

# --- hermes auth add nous（互動登入） ----------------------------------------------
step "hermes auth add nous (interactive Nous Portal sign-in)"
banner "follow the sign-in shown below (Nous Portal), approve in your phone browser; if a long URL or a code appears on screen, screenshot it and send it to Muse"
if as_hermes 'export PATH="$HOME/.local/bin:$PATH"; hermes auth add nous'; then
  NOUS_OK="yes"
  note "hermes auth add nous: OK"
else
  fail "hermes auth add nous failed (non-zero exit; see its output above). Nothing was faked; complete the Nous sign-in, then re-run."
fi

# --- webapp register（公開網址註冊） -------------------------------------------------
step "Register public URL with the webapp"
as_hermes "export PATH=\"\$HOME/.local/bin:\$PATH\"; hermes webapp register --public-url ${PUBLIC_URL}" \
  || fail "hermes webapp register --public-url ${PUBLIC_URL} failed (see output above)."
REGISTER_OK="yes"
note "webapp register: OK (${PUBLIC_URL})"

# --- webapp 綁 loopback ---------------------------------------------------------------
step "Pin webapp to loopback 127.0.0.1:9120"
as_hermes 'export PATH="$HOME/.local/bin:$PATH"; hermes webapp --host 127.0.0.1 --port 9120 --no-open' \
  || fail "hermes webapp --host 127.0.0.1 --port 9120 --no-open failed (see output above)."
note "webapp bound to 127.0.0.1:9120 (loopback only): OK"

# --- gateway restart ---------------------------------------------------------------------
step "Restart gateway and confirm status"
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
# 公開網址實測：530 或連不上表示 tunnel 尚未接通（董事長可能還在後台
# 建置），每 20 秒重試、最多約 3 分鐘；實際 HTTP 碼照實記錄，
# 200/3xx 才算通。
for _i in $(seq 1 10); do
  URL_CODE="$(fetch_url_code)"
  [ -n "${URL_CODE}" ] || URL_CODE="none"
  case "${URL_CODE}" in
    2??|3??) URL_OK="yes"; break ;;
  esac
  if [ "${_i}" -lt 10 ]; then
    note "public URL not answering yet (HTTP ${URL_CODE}); retrying in 20s ... (${_i}/10)"
    sleep 20
  fi
done
echo "CHECK public-url: ${PUBLIC_URL} -> HTTP ${URL_CODE}"

echo ""
echo "==================== H12 SUMMARY ===================="
if [ "${NOUS_OK}" = "yes" ]; then
  echo "NOUS AUTH:      OK (hermes auth add nous completed)"
else
  echo "NOUS AUTH:      NOT COMPLETED"
fi
if [ "${REGISTER_OK}" = "yes" ]; then
  echo "WEBAPP REGISTER: OK (${PUBLIC_URL})"
else
  echo "WEBAPP REGISTER: NOT COMPLETED"
fi
if [ "${WEBAPP_OK}" -eq 1 ]; then
  echo "GATEWAY:        ${GW_RUNNING}; webapp 9120 LISTENING"
else
  echo "GATEWAY:        ${GW_RUNNING}; webapp 9120 NOT LISTENING"
fi
if [ "${URL_OK}" = "yes" ]; then
  echo "PUBLIC_URL:     ${PUBLIC_URL} (HTTP ${URL_CODE})"
else
  echo "PUBLIC_URL:     ${PUBLIC_URL} NOT ANSWERING (HTTP ${URL_CODE})"
fi
echo "APP URL: ${PUBLIC_URL}"
echo "===================================================="
echo "In the Hermes app: choose Direct, enter the APP URL above"
echo "(no port number), and sign in with your Nous account."
if [ "${NOUS_OK}" = "yes" ] && [ "${REGISTER_OK}" = "yes" ] && [ "${WEBAPP_OK}" -eq 1 ] && [ "${URL_OK}" = "yes" ]; then
  echo "H12 DONE"
else
  echo "!!! H12 finished with FAILED checks above; fix the cause and re-run." >&2
  exit 1
fi
