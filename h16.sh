#!/usr/bin/env bash
# =============================================================================
# h16.sh — Hermes gateway 路徑 Provider error 深挖診斷（唯讀，不改任何設定）
#
# 背景：h15 全綠、CLI `hermes chat -q` PASS，但 App 開全新 session 傳訊
# 仍 Provider error（Kimi / Kimi Coding Plan could not answer this turn）。
# CLI 路徑通、gateway/webapp 路徑不通，同一 config/key/pool base_url。
# 本支查三件事：
#   1. auth.json 連線池 kimi-coding 條目所存金鑰 vs .env KIMI_API_KEY
#      是否同一把（只比 sha256、只印長度與 YES/NO，絕不印鑰或 hash）。
#   2. chat 失敗時間窗（16:12–16:16、16:38–16:43 UTC）的真正錯誤行
#      ——查全部近期 .log 檔與 user journal（不限 unit），原文照印。
#   3. gateway user unit 的 ExecStart／Environment（是否不同
#      HERMES_HOME／profile）與 .hermes 目錄、kimi-coding 命中檔案。
# 輸出保持短，H16 SUMMARY（<=12 行）置於最末（noVNC 不能上捲）。
# 執行方式（root shell，兩行短版）：
#   curl -O https://pailaw.tw/h16.sh
#   bash h16.sh
# =============================================================================

# 注意：不用 set -e；任何一步失敗都照實印出、繼續下一步。

HERMES_USER="hermes"
HERMES_HOME="/home/hermes"
NATIVE_DIR="${HERMES_HOME}/.hermes"
AUTH="${NATIVE_DIR}/auth.json"
ENVFILE="${NATIVE_DIR}/.env"

ENV_KEY_LEN="0"
POOL_KEY_LEN="absent"
KEYS_MATCH="NA"
LOG_COUNT="0"
TOP_ERROR="NONE"

note() { echo "$1"; }
fail() { echo "FAIL: $1" >&2; exit 1; }

# 以 hermes 帳號執行指令的 helper（沿用 h7／h12／h15 已驗證寫法）。
as_hermes() {
  local uid
  uid="$(id -u "${HERMES_USER}")"
  runuser -u "${HERMES_USER}" -- env \
    HOME="${HERMES_HOME}" \
    XDG_RUNTIME_DIR="/run/user/${uid}" \
    DBUS_SESSION_BUS_ADDRESS="unix:path=/run/user/${uid}/bus" \
    bash -lc "$1"
}

[ "$(id -u)" -eq 0 ] || fail "Run as root (current: $(whoami))."
id "${HERMES_USER}" >/dev/null 2>&1 || fail "User ${HERMES_USER} does not exist."
[ -d "${NATIVE_DIR}" ] || fail "${NATIVE_DIR} not found; native Hermes not installed."

# --- STEP 1：鑰匙比對（核心；只印長度與比對結果） --------------------------------
note "==> [STEP 1] Key compare: .env vs auth.json pool (values never printed)"
if ! command -v python3 >/dev/null 2>&1; then
  note "python3 missing; key compare skipped."
else
  KEY_OUT="$(python3 - "${ENVFILE}" "${AUTH}" <<'PYEOF'
import hashlib, json, sys
envfile, authfile = sys.argv[1], sys.argv[2]

def clean(v):
    v = v.strip().strip('\r')
    if len(v) >= 2 and v[0] == v[-1] and v[0] in ('"', "'"):
        v = v[1:-1]
    return v.strip()

env_key = None
try:
    with open(envfile, encoding='utf-8', errors='replace') as f:
        for line in f:
            s = line.strip()
            if s.startswith('export '):
                s = s[len('export '):].lstrip()
            if s.startswith('KIMI_API_KEY') and '=' in s:
                env_key = clean(s.split('=', 1)[1])
                break
except Exception:
    env_key = None

pool_key = None
try:
    with open(authfile, encoding='utf-8') as f:
        data = json.load(f)
except Exception:
    data = None

def find_pool(o):
    # 找 credential_pool 或任何名為 kimi-coding 的條目
    found = []
    if isinstance(o, dict):
        for k, v in o.items():
            if k == 'kimi-coding':
                found.append(v)
            else:
                found.extend(find_pool(v))
    elif isinstance(o, list):
        for v in o:
            found.extend(find_pool(v))
    return found

KEY_FIELDS = ('api_key', 'key', 'token', 'access_token', 'secret')
def find_key(o):
    if isinstance(o, dict):
        for k, v in o.items():
            if k.lower() in KEY_FIELDS and isinstance(v, str) and v.strip():
                return v.strip()
        for v in o.values():
            r = find_key(v)
            if r:
                return r
    elif isinstance(o, list):
        for v in o:
            r = find_key(v)
            if r:
                return r
    return None

if data is not None:
    for entry in find_pool(data):
        pool_key = find_key(entry)
        if pool_key:
            break

print('ENV_KEY_LEN=%d' % (len(env_key) if env_key else 0))
if pool_key:
    print('POOL_KEY_LEN=%d' % len(pool_key))
else:
    print('POOL_KEY_LEN=absent')
if env_key and pool_key:
    same = hashlib.sha256(env_key.encode()).hexdigest() == \
           hashlib.sha256(pool_key.encode()).hexdigest()
    print('KEYS_MATCH=%s' % ('YES' if same else 'NO'))
else:
    print('KEYS_MATCH=NA')
PYEOF
)"
  printf '%s\n' "${KEY_OUT}"
  ENV_KEY_LEN="$(printf '%s\n' "${KEY_OUT}" | grep '^ENV_KEY_LEN=' | tail -n 1 | cut -d= -f2)"
  POOL_KEY_LEN="$(printf '%s\n' "${KEY_OUT}" | grep '^POOL_KEY_LEN=' | tail -n 1 | cut -d= -f2)"
  KEYS_MATCH="$(printf '%s\n' "${KEY_OUT}" | grep '^KEYS_MATCH=' | tail -n 1 | cut -d= -f2)"
  [ -n "${ENV_KEY_LEN}" ] || ENV_KEY_LEN="0"
  [ -n "${POOL_KEY_LEN}" ] || POOL_KEY_LEN="absent"
  [ -n "${KEYS_MATCH}" ] || KEYS_MATCH="NA"
fi

# --- STEP 2：近期 log 檔盤點 -------------------------------------------------------
note "==> [STEP 2] Recent .log files (last 180 min, max 10)"
LOG_LIST="$(find "${HERMES_HOME}" -name '*.log' -mmin -180 -type f 2>/dev/null | head -n 10)"
if [ -n "${LOG_LIST}" ]; then
  LOG_COUNT="$(printf '%s\n' "${LOG_LIST}" | grep -c .)"
  printf '%s\n' "${LOG_LIST}" | while IFS= read -r LF; do
    note "LOG: ${LF} (mtime $(date -r "${LF}" '+%H:%M' 2>/dev/null || echo '?'))"
  done
else
  note "no recent .log files found."
fi

# --- STEP 3：真錯誤行（兩時間窗 UTC；每來源 <=8 行、總量 <=30 行） -------------------
note "==> [STEP 3] Error lines (windows 16:12-16:16, 16:38-16:43 UTC)"
ERR_TMP="$(mktemp)"
WIN_RE='2026-12-30 16:(1[2-6]|3[89]|4[0-3]):'
ERR_RE='error|exception|traceback|fail|invalid|unauthor|401|403|404|429|api'
collect() { # stdin=raw lines -> append filtered (<=8) to ERR_TMP
  grep -iE "${ERR_RE}" 2>/dev/null | grep -v -i 'registered' | head -n 8 >> "${ERR_TMP}" || true
}
if [ -n "${LOG_LIST}" ]; then
  printf '%s\n' "${LOG_LIST}" | while IFS= read -r LF; do
    grep -E "${WIN_RE}" "${LF}" 2>/dev/null | collect "file"
  done
fi
{ TZ=UTC journalctl --user --no-pager --since "2026-12-30 16:12:00" --until "2026-12-30 16:16:59" 2>/dev/null \
    | grep -E "${WIN_RE}"; \
  TZ=UTC journalctl --user --no-pager --since "2026-12-30 16:38:00" --until "2026-12-30 16:43:59" 2>/dev/null \
    | grep -E "${WIN_RE}"; } | collect "journal"
ERR_LINES="$(head -n 30 "${ERR_TMP}")"
rm -f "${ERR_TMP}"
if [ -n "${ERR_LINES}" ]; then
  printf '%s\n' "${ERR_LINES}"
  TOP_ERROR="$(printf '%s\n' "${ERR_LINES}" | grep -iE 'kimi|moonshot|provider' | head -n 1)"
  [ -n "${TOP_ERROR}" ] || TOP_ERROR="$(printf '%s\n' "${ERR_LINES}" | head -n 1)"
else
  note "(no matching error lines in either window)"
  TOP_ERROR="NONE"
fi

# --- STEP 4：gateway 單位與目錄盤點 --------------------------------------------------
note "==> [STEP 4] Gateway unit (ExecStart / Environment) + dirs"
UNITS="$(as_hermes 'systemctl --user list-units --type=service --all --no-legend 2>/dev/null | grep -i hermes' | awk '{print $1}')"
if [ -n "${UNITS}" ]; then
  printf '%s\n' "${UNITS}" | while IFS= read -r U; do
    as_hermes "systemctl --user cat '${U}'" 2>/dev/null \
      | grep -E '^(ExecStart|Environment)=' | head -n 4 \
      | sed "s|^|[${U}] |"
  done
else
  note "no hermes user units found."
fi
note "--- ls ${NATIVE_DIR} ---"
ls "${NATIVE_DIR}" 2>/dev/null | tr '\n' ' '; echo
note "--- files mentioning kimi-coding (json/yaml, max 10) ---"
grep -ril 'kimi-coding' "${NATIVE_DIR}" --include='*.json' --include='*.yaml' 2>/dev/null | head -n 10 \
  || note "(none)"

# --- H16 SUMMARY（<=12 行，置於最末） ---------------------------------------------------
echo "=============== H16 SUMMARY ==============="
echo "KEYS_MATCH: ${KEYS_MATCH}"
echo "POOL_KEY_LEN: ${POOL_KEY_LEN}"
echo "ENV_KEY_LEN: ${ENV_KEY_LEN}"
echo "LOG_SOURCES: ${LOG_COUNT}"
echo "TOP ERROR: ${TOP_ERROR}"
echo "H16 DONE (read-only diagnostic; nothing was changed)"
