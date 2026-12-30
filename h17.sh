#!/usr/bin/env bash
# =============================================================================
# h17.sh — Hermes gateway「有回應卻判失敗」深挖診斷（唯讀；僅 STEP 3 對
# Moonshot 各打一發最小測試呼叫，不改任何設定、金鑰值絕不印出）
#
# 背景：h16 新證據——
#   1. auth.json 連線池中沒有 kimi-coding 的金鑰（POOL_KEY=absent），
#      池鑰理論排除；.env KIMI_API_KEY 長度 62。
#   2. gateway 日誌顯示每次失敗回合都是先
#      「response ready: platform=local ... time=8.5-9.4s api_calls=1
#        response=309 chars」
#      緊接「Transient agent failure in session local-8bc92d... —
#        persisting user message so conversation context is preserved
#        on retry」
#      ——供應商有回應、固定 309 字、gateway 收到後才判定失敗。
# 本支查三件事：
#   1. response_store.db 中最接近 2026-12-30 16:39 UTC 那筆回應的本文
#      全文（預期約 309 字；模型輸出、非秘密，照印）。查不到改 grep
#      session id 8bc92d7036 的 log 前後文。
#   2. 「Transient agent failure」完整行與同 session 的 ERROR/WARNING
#      原文（排除 account_usage 與 registered 雜訊）。
#   3. 工具清單對照實驗：同鑰、同 model、同訊息「嗨，你好」，
#      (a) 無 tools、(b) 帶一個 dummy function tool，各打一發
#      Moonshot chat completion，印 HTTP 狀態碼與回應前 400 字元。
# 輸出保持短，H17 SUMMARY（<=12 行）置於最末（noVNC 不能上捲）。
# 執行方式（root shell，兩行短版）：
#   curl -O https://pailaw.tw/h17.sh
#   bash h17.sh
# =============================================================================

# 注意：不用 set -e；任何一步失敗都照實印出、繼續下一步。

HERMES_USER="hermes"
HERMES_HOME="/home/hermes"
NATIVE_DIR="${HERMES_HOME}/.hermes"
ENVFILE="${NATIVE_DIR}/.env"
RESP_DB="${NATIVE_DIR}/response_store.db"
LOGDIR="${NATIVE_DIR}/logs"
SESSION_FRAG="8bc92d7036"
MOONSHOT_URL="https://api.moonshot.ai/v1/chat/completions"

RESP_FOUND="NONE"
RESP_120="NONE"
FAIL_REASON="NONE"
NOTOOLS_HTTP="NA"
TOOLS_HTTP="NA"

note() { echo "$1"; }
fail() { echo "FAIL: $1" >&2; exit 1; }

# 以 hermes 帳號執行指令的 helper（沿用 h7／h12／h15／h16 已驗證寫法）。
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

# --- STEP 1：309 字回應本文 ---------------------------------------------------------
note "==> [STEP 1] Response body near 2026-12-30 16:39 UTC (session ${SESSION_FRAG})"
if [ -f "${RESP_DB}" ] && command -v python3 >/dev/null 2>&1; then
  RESP_OUT="$(python3 - "${RESP_DB}" "${SESSION_FRAG}" <<'PYEOF'
import datetime, sqlite3, sys

db, frag = sys.argv[1], sys.argv[2]
target = datetime.datetime(2026, 12, 30, 16, 39,
                           tzinfo=datetime.timezone.utc).timestamp()

def norm(v):
    if v is None:
        return None
    if isinstance(v, (int, float)):
        x = float(v)
        if x > 1e14:
            x /= 1e6
        elif x > 1e11:
            x /= 1e3
        return x
    s = str(v).strip()
    for fmt in ("%Y-%m-%d %H:%M:%S.%f", "%Y-%m-%d %H:%M:%S",
                "%Y-%m-%dT%H:%M:%S.%f", "%Y-%m-%dT%H:%M:%S"):
        try:
            return datetime.datetime.strptime(s[:26], fmt) \
                .replace(tzinfo=datetime.timezone.utc).timestamp()
        except Exception:
            pass
    try:
        return datetime.datetime.fromisoformat(
            s.replace('Z', '+00:00')).timestamp()
    except Exception:
        return None

con = None
for uri in ('file:%s?mode=ro' % db, None):
    try:
        con = sqlite3.connect(uri, uri=bool(uri)) if uri else \
            sqlite3.connect(db)
        break
    except Exception:
        con = None
if con is None:
    print('RESPDB_OPEN_FAILED')
    sys.exit(0)

cur = con.cursor()
try:
    tables = [r[0] for r in cur.execute(
        "SELECT name FROM sqlite_master WHERE type='table'")]
except Exception:
    tables = []

best = None  # (session_match_rank, timediff, text, tval)
for t in tables:
    try:
        cols = [r[1] for r in cur.execute('PRAGMA table_info("%s")' % t)]
    except Exception:
        continue
    if not cols:
        continue
    tcols = [c for c in cols if any(k in c.lower() for k in
             ('creat', 'time', 'ts', 'date', 'updated'))]
    xcols = [c for c in cols if any(k in c.lower() for k in
             ('response', 'content', 'text', 'body', 'message', 'output'))]
    scols = [c for c in cols if 'session' in c.lower()]
    try:
        rows = cur.execute('SELECT * FROM "%s"' % t).fetchall()
    except Exception:
        continue
    for row in rows:
        d = dict(zip(cols, row))
        texts = [str(d[c]) for c in xcols
                 if d.get(c) is not None and str(d[c]).strip()]
        if not texts:
            texts = [str(v) for v in row
                     if isinstance(v, str) and len(v) > 20]
        if not texts:
            continue
        text = max(texts, key=len)
        tv = None
        for c in tcols:
            tv = norm(d.get(c))
            if tv is not None:
                break
        smatch = 0
        for c in scols:
            if frag in str(d.get(c) or ''):
                smatch = 1
                break
        diff = abs(tv - target) if tv is not None else 1e15
        cand = (smatch, -diff, text, tv)
        if best is None or (cand[0], cand[1]) > (best[0], best[1]):
            best = (smatch, -diff, text, tv)

if best is None:
    print('RESPDB_NO_ROWS')
else:
    text = best[2]
    print('RESP_TIME_EPOCH=%s' % (best[3] if best[3] is not None else '?'))
    print('RESP_SESSION_MATCH=%d' % best[0])
    print('--- response body (full) ---')
    print(text[:3000])
    print('--- end response body ---')
    flat = ' '.join(text.split())
    print('RESP120=%s' % flat[:120])
PYEOF
)"
  printf '%s\n' "${RESP_OUT}"
  if printf '%s\n' "${RESP_OUT}" | grep -q '^RESP120='; then
    RESP_120="$(printf '%s\n' "${RESP_OUT}" | grep '^RESP120=' | tail -n 1 | cut -d= -f2-)"
    RESP_FOUND="db"
  else
    note "RESPONSE_STORE=notfound (db present but no usable row)"
  fi
else
  note "RESPONSE_STORE=notfound (no db file or no python3)"
fi
if [ "${RESP_FOUND}" = "NONE" ]; then
  note "--- fallback: grep session ${SESSION_FRAG} in newest logs (context 3, max 20 lines) ---"
  NEWEST_LOGS="$(ls -t "${LOGDIR}"/* 2>/dev/null | head -n 3)"
  if [ -n "${NEWEST_LOGS}" ]; then
    # shellcheck disable=SC2086
    grep -h -C 3 "${SESSION_FRAG}" ${NEWEST_LOGS} 2>/dev/null | head -n 20 \
      || note "(session id not found in logs)"
  else
    note "(no log files under ${LOGDIR})"
  fi
fi

# --- STEP 2：失敗原因原文 -------------------------------------------------------------
note "==> [STEP 2] Transient failure lines (full) + session ERROR/WARNING"
NEWEST_LOGS="$(ls -t "${LOGDIR}"/* 2>/dev/null | head -n 3)"
TRANSIENT=""
SESS_ERR=""
if [ -n "${NEWEST_LOGS}" ]; then
  # shellcheck disable=SC2086
  TRANSIENT="$(grep -h 'Transient agent failure' ${NEWEST_LOGS} 2>/dev/null | tail -n 3)"
  # shellcheck disable=SC2086
  SESS_ERR="$(grep -h "${SESSION_FRAG}" ${NEWEST_LOGS} 2>/dev/null \
    | grep -iE 'error|warning' | grep -viE 'account_usage|registered' \
    | head -n 10)"
fi
J_TRANSIENT="$(as_hermes 'TZ=UTC journalctl --user --no-pager --since "2026-12-30 16:00:00" --until "2026-12-30 17:10:00" 2>/dev/null | grep "Transient agent failure" | tail -n 3' 2>/dev/null)"
[ -n "${J_TRANSIENT}" ] && TRANSIENT="$(printf '%s\n%s\n' "${TRANSIENT}" "${J_TRANSIENT}" | grep . | tail -n 3)"
if [ -n "${TRANSIENT}" ]; then
  note "--- Transient agent failure (last 3, full lines) ---"
  printf '%s\n' "${TRANSIENT}"
else
  note "(no Transient agent failure lines found)"
fi
if [ -n "${SESS_ERR}" ]; then
  note "--- session ${SESSION_FRAG} ERROR/WARNING (max 10) ---"
  printf '%s\n' "${SESS_ERR}"
  FAIL_REASON="$(printf '%s\n' "${SESS_ERR}" | head -n 1 | cut -c -220)"
elif [ -n "${TRANSIENT}" ]; then
  FAIL_REASON="$(printf '%s\n' "${TRANSIENT}" | tail -n 1 | cut -c -220)"
fi

# --- STEP 3：工具清單對照實驗（同鑰同 model；各一發） ----------------------------------
note "==> [STEP 3] Moonshot A/B: (a) no tools vs (b) dummy tool (key never printed)"
if ! command -v python3 >/dev/null 2>&1; then
  note "python3 missing; A/B test skipped."
else
  AB_OUT="$(python3 - "${ENVFILE}" "${MOONSHOT_URL}" <<'PYEOF'
import json, sys, urllib.request, urllib.error

envfile, url = sys.argv[1], sys.argv[2]

def clean(v):
    v = v.strip().strip('\r')
    if len(v) >= 2 and v[0] == v[-1] and v[0] in ('"', "'"):
        v = v[1:-1]
    return v.strip()

key = None
try:
    with open(envfile, encoding='utf-8', errors='replace') as f:
        for line in f:
            s = line.strip()
            if s.startswith('export '):
                s = s[len('export '):].lstrip()
            if s.startswith('KIMI_API_KEY') and '=' in s:
                key = clean(s.split('=', 1)[1])
                break
except Exception:
    key = None

if not key:
    print('AB_SKIPPED=no-key')
    sys.exit(0)

base = {
    "model": "kimi-for-coding",
    "messages": [{"role": "user", "content": "嗨，你好"}],
    "max_tokens": 64,
}
dummy_tool = {
    "type": "function",
    "function": {
        "name": "dummy_ping",
        "description": "Dummy tool used only for provider diagnosis.",
        "parameters": {
            "type": "object",
            "properties": {"x": {"type": "string"}},
        },
    },
}

def call(label, payload):
    data = json.dumps(payload).encode('utf-8')
    req = urllib.request.Request(url, data=data, method='POST')
    req.add_header('Authorization', 'Bearer ' + key)
    req.add_header('Content-Type', 'application/json')
    try:
        with urllib.request.urlopen(req, timeout=60) as resp:
            body = resp.read().decode('utf-8', errors='replace')
            code = resp.status
    except urllib.error.HTTPError as e:
        try:
            body = e.read().decode('utf-8', errors='replace')
        except Exception:
            body = ''
        code = e.code
    except Exception as e:
        print('%s_HTTP=ERR %s' % (label, type(e).__name__))
        print('%s_BODY=%s' % (label, str(e)[:400]))
        return
    print('%s_HTTP=%s' % (label, code))
    print('%s_BODY=%s' % (label, body[:400]))

call('NOTOOLS', dict(base))
p2 = dict(base)
p2['tools'] = [dummy_tool]
call('TOOLS', p2)
PYEOF
)"
  printf '%s\n' "${AB_OUT}"
  NOTOOLS_HTTP="$(printf '%s\n' "${AB_OUT}" | grep '^NOTOOLS_HTTP=' | tail -n 1 | cut -d= -f2)"
  TOOLS_HTTP="$(printf '%s\n' "${AB_OUT}" | grep '^TOOLS_HTTP=' | tail -n 1 | cut -d= -f2)"
  [ -n "${NOTOOLS_HTTP}" ] || NOTOOLS_HTTP="NA"
  [ -n "${TOOLS_HTTP}" ] || TOOLS_HTTP="NA"
fi

# --- H17 SUMMARY（<=12 行，置於最末） ---------------------------------------------------
echo "=============== H17 SUMMARY ==============="
echo "RESPONSE_309: ${RESP_120}"
echo "FAIL REASON: ${FAIL_REASON}"
echo "NOTOOLS HTTP: ${NOTOOLS_HTTP}"
echo "TOOLS HTTP: ${TOOLS_HTTP}"
echo "H17 DONE (read-only diagnostic; only 2 test calls to Moonshot)"

