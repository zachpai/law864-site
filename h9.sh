#!/usr/bin/env bash
# =============================================================================
# h9.sh — Hermes 手機連線改走官方推薦方式：Tailscale Serve + Nous Portal OAuth
# （以 root 在 VPS 主控台執行；互動式，中途需董事長親自做兩個動作）
#
# 定案（董事長 2026-12-30 22:51 親令「到底什麼方式正確，馬上問公司」）：
#   照 Nous Research 官方文件做，不再自創。先前兩條路都已作廢：
#   甲（App 以 SSH 密碼登入）——伺服器已照定案關閉 SSH 密碼登入，
#     App 實測報 "This SSH server doesn't allow password sign-in."；
#   乙（App 以 SSH 金鑰登入）——董事長私鑰隨 Termius 刪除遺失。
#   官方方式不需要 SSH 密碼、也不需要私鑰：gateway 的 webapp 維持
#   綁在 127.0.0.1:9120，前面以 Tailscale Serve 在董事長自己的
#   tailnet 內提供 https 入口，登入用 Nous Portal OAuth（官方強烈
#   推薦、優於 basic 帳密）。App 端選 Direct、輸入 https://<主機名>
#   （不加 port），App 會自動改走 Browser 以 Nous 帳號登入。
#
# 官方依據（Nous Research 官方文件 hermesagent.com/docs，2026-12-30 查證）：
#   Mobile 頁："Keep webapp.host bound to loopback (127.0.0.1, port
#   9120) and front the gateway Webapp with Tailscale Serve or
#   Cloudflare Tunnel"；登入 "Authenticate with Nous Portal OAuth
#   (strongly recommended over basic username/password auth)"。
#   官方流程：tailscale serve --bg 9120 -> hermes auth add nous ->
#   hermes webapp register --public-url https://<host> ->
#   hermes webapp --host 127.0.0.1 --port 9120 --no-open ->
#   hermes gateway restart。
#
# 本腳本不碰：sshd 設定、Hermes 的 model 設定（Kimi 已於 h7 切換
# 完成並驗證 PASS）、Docker。只做：裝 Tailscale（未裝才裝）、
# tailscale up、tailscale serve、hermes auth add nous、webapp
# register、webapp loopback 設定、gateway restart 與驗證。
#
# 董事長中途要做的兩個動作（腳本會停下來等，畫面有大字提示）：
#   1. STEP 3：tailscale up 印出授權網址 -> 用手機開該網址、以
#      「與手機 Tailscale App 相同」的帳號登入並核准這台機器。
#   2. STEP 5：hermes auth add nous 顯示 Nous Portal 登入指示 ->
#      用手機瀏覽器照指示登入並核准。
#
# 全程不印任何金鑰或密碼。任一步失敗即在該步安全停止並註明卡點，
# 不假裝成功。冪等：可重跑（已連線／已安裝會自動跳過）。
# 執行方式（root shell）：
#   curl -fsSL https://pailaw.tw/h9.sh -o /root/h9.sh && bash /root/h9.sh
#   或兩行短版：curl -O https://pailaw.tw/h9.sh ；bash h9.sh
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

TS_HOST=""
TS_IP=""
PUBLIC_URL=""
NOUS_OK="no"
SERVE_OK="no"
GW_RUNNING="not confirmed"
WEBAPP_OK=0

# --- 前置檢查 ---------------------------------------------------------------
step "Pre-checks (root, interactive TTY, native Hermes, gateway usable)"
[ "$(id -u)" -eq 0 ] || fail "Run as root (current: $(whoami))."
if [ ! -t 0 ]; then
  fail "stdin is not a TTY; steps 3 and 5 are interactive (Tailscale sign-in, Nous sign-in). Run this script directly in the console, not via a pipe."
fi
id "${HERMES_USER}" >/dev/null 2>&1 || fail "User ${HERMES_USER} does not exist on this VPS."
[ -d "${NATIVE_DIR}" ] || fail "${NATIVE_DIR} not found; native Hermes does not appear to be installed."
GW_PRE="$(as_hermes 'export PATH="$HOME/.local/bin:$PATH"; hermes gateway status' 2>&1)" \
  || fail "hermes gateway status failed to run; native gateway not usable. Fix the native Hermes install first, then re-run."
printf '%s\n' "${GW_PRE}"
note "root OK; interactive TTY OK; native Hermes found; gateway status command OK."

# --- 安裝 Tailscale（未裝才裝） ----------------------------------------------
step "Install Tailscale (official installer; skipped if already installed)"
if command -v tailscale >/dev/null 2>&1; then
  note "Tailscale already installed: $(tailscale version 2>/dev/null | head -n 1)"
else
  note "Installing Tailscale via the official installer (https://tailscale.com/install.sh) ..."
  curl -fsSL https://tailscale.com/install.sh | sh \
    || fail "Tailscale installer failed (see output above)."
  command -v tailscale >/dev/null 2>&1 \
    || fail "tailscale command still not found after install."
  note "Installed: $(tailscale version 2>/dev/null | head -n 1)"
fi

# --- tailscale up（互動授權） -------------------------------------------------
step "tailscale up (interactive sign-in; skipped if already up)"
TS_JSON="$(tailscale status --json 2>/dev/null)" || TS_JSON=""
if printf '%s' "${TS_JSON}" | grep -q '"BackendState":[[:space:]]*"Running"'; then
  note "Tailscale already up (BackendState: Running); sign-in skipped."
else
  banner "open the URL below on your phone, sign in with the SAME Tailscale account as your phone app, approve this machine"
  tailscale up \
    || fail "tailscale up did not complete. Finish the sign-in in the browser, then re-run."
  note "tailscale up: OK"
fi
TS_JSON="$(tailscale status --json 2>/dev/null)" \
  || fail "tailscale status failed after up; cannot read this machine's Tailscale identity."
# 取 Self.DNSName（去尾點）與 Tailscale IP：優先 python3 解析 JSON，
# 失敗退回 grep/sed 取第一個 DNSName（JSON 中 Self 段在 Peer 段之前）。
if command -v python3 >/dev/null 2>&1; then
  TS_HOST="$(printf '%s' "${TS_JSON}" | python3 -c 'import sys, json
try:
    d = json.load(sys.stdin)
    print(d.get("Self", {}).get("DNSName", "").rstrip("."), end="")
except Exception:
    pass' 2>/dev/null)"
  TS_IP="$(printf '%s' "${TS_JSON}" | python3 -c 'import sys, json
try:
    d = json.load(sys.stdin)
    ips = d.get("Self", {}).get("TailscaleIPs", [])
    print(ips[0] if ips else "", end="")
except Exception:
    pass' 2>/dev/null)"
fi
if [ -z "${TS_HOST}" ]; then
  TS_HOST="$(printf '%s' "${TS_JSON}" \
    | grep -o '"DNSName"[[:space:]]*:[[:space:]]*"[^"]*"' | head -n 1 \
    | sed -e 's/^.*"DNSName"[[:space:]]*:[[:space:]]*"//' -e 's/"$//' -e 's/\.$//')"
fi
[ -n "${TS_IP}" ] || TS_IP="$(tailscale ip -4 2>/dev/null | head -n 1)"
[ -n "${TS_HOST}" ] \
  || fail "Could not read Self.DNSName from tailscale status. Check that MagicDNS is enabled in the Tailscale admin console, then re-run."
PUBLIC_URL="https://${TS_HOST}"
note "Tailscale host: ${TS_HOST}"
note "Tailscale IP: ${TS_IP:-unknown}"
note "Public URL (for webapp register and the app): ${PUBLIC_URL}"

# --- tailscale serve ----------------------------------------------------------
step "tailscale serve --bg 9120 (front the loopback webapp over https)"
tailscale serve --bg 9120 \
  || fail "tailscale serve --bg 9120 failed (see output above)."
SERVE_OUT="$(tailscale serve status 2>&1)" || SERVE_OUT=""
printf '%s\n' "${SERVE_OUT}"
printf '%s' "${SERVE_OUT}" | grep -q '9120' \
  || fail "tailscale serve status does not show a 9120 entry; Serve did not take effect."
SERVE_OK="yes"
note "Tailscale Serve is fronting 127.0.0.1:9120 at ${PUBLIC_URL}."

# --- hermes auth add nous（互動登入） ------------------------------------------
step "hermes auth add nous (interactive Nous Portal sign-in)"
banner "follow the sign-in shown below (Nous Portal), approve in your phone browser"
if as_hermes 'export PATH="$HOME/.local/bin:$PATH"; hermes auth add nous'; then
  NOUS_OK="yes"
  note "hermes auth add nous: OK"
else
  fail "hermes auth add nous failed (non-zero exit; see its output above). Nothing was faked; complete the Nous sign-in, then re-run."
fi

# --- webapp register + loopback + gateway restart ------------------------------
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

# --- 驗證 ----------------------------------------------------------------------
step "Verify: webapp port 9120 listening, Tailscale Serve entry present"
for _i in 1 2 3 4 5 6; do
  if ss -tln 2>/dev/null | grep -Eq ':9120[[:space:]]'; then WEBAPP_OK=1; break; fi
  sleep 5
done
if [ "${WEBAPP_OK}" -eq 1 ]; then
  echo "CHECK webapp-9120: LISTENING"
else
  echo "CHECK webapp-9120: NOT LISTENING"
fi
SERVE_FINAL="$(tailscale serve status 2>&1)" || SERVE_FINAL=""
printf '%s\n' "${SERVE_FINAL}"
if printf '%s' "${SERVE_FINAL}" | grep -q '9120'; then
  SERVE_OK="yes"
  echo "CHECK tailscale-serve: 9120 entry present"
else
  SERVE_OK="no"
  echo "CHECK tailscale-serve: 9120 entry MISSING"
fi

echo ""
echo "==================== H9 SUMMARY ===================="
echo "TAILSCALE HOST: ${TS_HOST} (${TS_IP:-unknown})"
if [ "${SERVE_OK}" = "yes" ]; then
  echo "SERVE:          ${PUBLIC_URL} -> 127.0.0.1:9120 (active)"
else
  echo "SERVE:          NOT ACTIVE (see serve status above)"
fi
echo "PUBLIC_URL:     ${PUBLIC_URL}"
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
if [ "${WEBAPP_OK}" -eq 1 ] && [ "${SERVE_OK}" = "yes" ] && [ "${NOUS_OK}" = "yes" ]; then
  echo "H9 DONE"
else
  echo "!!! H9 finished with FAILED checks above; fix the cause and re-run." >&2
  exit 1
fi
