#!/usr/bin/env bash
# =============================================================================
# h15.sh — Hermes kimi-coding 修復＋驗證（原廠 issue #68239 workaround）
#
# 背景（Nous 原廠查證定案）：
#   1. kimi-coding 設定結構：config.yaml 頂層 model: 底下
#      provider: kimi-coding ＋ default: kimi-for-coding。
#   2. 金鑰分兩種、端點不同，配錯回 401：
#      sk-kimi- 開頭（Kimi Code）-> https://api.kimi.com/coding/v1
#      舊 Moonshot 鑰（sk- 非 sk-kimi-）-> https://api.moonshot.ai/v1
#   3. 原廠已知 issue #68239：credential pool（~/.hermes/auth.json）中
#      kimi-coding 的 base_url 若與鑰型不符，第一次呼叫 401 後該
#      credential 被標記 exhausted、永不重試——App 連得上、每回合
#      Provider error。本腳本即原廠 workaround：修正 pool base_url、
#      清 exhausted、restart gateway。
#   4. gateway 對 config 的 model/provider 變更只套用到新 session；
#      .env 金鑰每回合重讀。
#
# 本腳本：先備份再動手；只做最小修改（config 只動 model: 區塊的
# provider/default 兩行；auth.json 只動 kimi-coding 條目的 base_url
# 與 exhausted/disabled 欄位）；金鑰值絕不印出；輸出保持短，
# H15 SUMMARY（<=10 行）置於最末。
# 執行方式（root shell，兩行短版）：
#   curl -O https://pailaw.tw/h15.sh
#   bash h15.sh
# =============================================================================

# 注意：不用 set -e；任何一步失敗都照實印出、繼續下一步。

HERMES_USER="hermes"
HERMES_HOME="/home/hermes"
NATIVE_DIR="${HERMES_HOME}/.hermes"
CONFIG="${NATIVE_DIR}/config.yaml"
AUTH="${NATIVE_DIR}/auth.json"
ENVFILE="${NATIVE_DIR}/.env"
TS="$(date +%Y%m%d-%H%M%S)"

TARGET_PROVIDER="kimi-coding"
TARGET_MODEL="kimi-for-coding"

KEY_TYPE="unknown"
TARGET=""
ENV_BASE_URL="unset"
CONFIG_MODEL="unknown"
POOL="absent"
GATEWAY="unknown"
CLI_TEST="FAIL"

note() { echo "$1"; }
fail() { echo "FAIL: $1" >&2; exit 1; }

# 金鑰類欄位遮罩（印 config 區塊時用）
MASK_SED='s/^([[:space:]]*[^:]*([Kk]ey|[Tt]oken|[Ss]ecret|[Pp]assword)[^:]*:).*/\1 **MASKED**/'

# 以 hermes 帳號執行指令的 helper（逐字沿用 h7／h12／h14 已驗證寫法）。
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

# --- STEP 1：備份 ---------------------------------------------------------------
note "==> [STEP 1] Backup (suffix .bak-h15-${TS})"
for F in "${CONFIG}" "${AUTH}" "${ENVFILE}"; do
  if [ -f "${F}" ]; then
    cp -a "${F}" "${F}.bak-h15-${TS}" && note "backup ok: $(basename "${F}")" \
      || note "backup FAILED: $(basename "${F}")"
  else
    note "backup skip (absent): $(basename "${F}")"
  fi
done

# --- STEP 2：鑰型判定（只印類型，絕不印金鑰字元） --------------------------------
note "==> [STEP 2] Key type (value never printed)"
KEYVAL=""
if [ -f "${ENVFILE}" ]; then
  KEYVAL="$(awk -F= '/^[[:space:]]*(export[[:space:]]+)?KIMI_API_KEY[[:space:]]*=/{v=$0; sub(/^[^=]*=/,"",v); print v; exit}' "${ENVFILE}")"
  KEYVAL="$(printf '%s' "${KEYVAL}" | tr -d ' \t\r')"
  KEYVAL="${KEYVAL%\"}"; KEYVAL="${KEYVAL#\"}"; KEYVAL="${KEYVAL%\'}"; KEYVAL="${KEYVAL#\'}"
fi
case "${KEYVAL}" in
  sk-kimi-*) KEY_TYPE="sk-kimi";  TARGET="https://api.kimi.com/coding/v1" ;;
  sk-*)      KEY_TYPE="sk-legacy"; TARGET="https://api.moonshot.ai/v1" ;;
  *)         KEY_TYPE="unknown";  TARGET="" ;;
esac
unset KEYVAL
note "KEY_TYPE=${KEY_TYPE} TARGET=${TARGET:-none}"

# --- STEP 3：.env 的 KIMI_BASE_URL 檢查 ------------------------------------------
note "==> [STEP 3] .env KIMI_BASE_URL check"
ENV_BASE_URL="unset"
if [ -f "${ENVFILE}" ] && grep -Eq '^[[:space:]]*KIMI_BASE_URL[[:space:]]*=' "${ENVFILE}"; then
  CUR_URL="$(grep -E '^[[:space:]]*KIMI_BASE_URL[[:space:]]*=' "${ENVFILE}" | head -n 1 | cut -d= -f2- | tr -d ' \t\r"')"
  CUR_URL="${CUR_URL%\'}"; CUR_URL="${CUR_URL#\'}"
  if [ -z "${TARGET}" ]; then
    ENV_BASE_URL="kept(key-type-unknown)"
    note "KIMI_BASE_URL present (${CUR_URL}); key type unknown, left as-is."
  elif [ "${CUR_URL}" = "${TARGET}" ]; then
    ENV_BASE_URL="ok"
    note "KIMI_BASE_URL matches target; ok."
  else
    TMP_ENV="$(mktemp)"
    sed -E 's|^([[:space:]]*KIMI_BASE_URL[[:space:]]*=.*)$|# h15-disabled: \1|' "${ENVFILE}" > "${TMP_ENV}" \
      && cat "${TMP_ENV}" > "${ENVFILE}" \
      && ENV_BASE_URL="fixed" \
      && note "KIMI_BASE_URL was ${CUR_URL} (target ${TARGET}); line commented out." \
      || note "KIMI_BASE_URL fix FAILED."
    rm -f "${TMP_ENV}"
  fi
else
  note "KIMI_BASE_URL not set in .env."
fi

# --- STEP 4：config.yaml model: 區塊修復（最小修改，禁止整檔重寫） -----------------
note "==> [STEP 4] config.yaml model section fix"
if [ ! -f "${CONFIG}" ]; then
  note "config.yaml NOT FOUND; skipped."
elif ! command -v python3 >/dev/null 2>&1; then
  note "python3 missing; config fix skipped."
else
  TMP_CFG="$(mktemp)"
  CFG_CHANGED="$(python3 - "${CONFIG}" "${TMP_CFG}" <<'PYEOF'
import re, sys
src, dst = sys.argv[1], sys.argv[2]
with open(src, encoding='utf-8', errors='replace') as f:
    lines = f.read().split('\n')
changed = []
def find_header():
    for i, ln in enumerate(lines):
        if re.match(r'^model\s*:\s*(#.*)?$', ln):
            return i
    return None
def block_end(hdr):
    j = hdr + 1
    while j < len(lines) and not re.match(r'^[^ \t#]', lines[j]):
        j += 1
    return j
def find_key(hdr, end, name):
    for j in range(hdr + 1, end):
        ln = lines[j]
        if re.match(r'^\s*#', ln):
            continue
        m = re.match(r'^(\s+)' + name + r'\s*:\s*(.*?)\s*$', ln)
        if m:
            return j, m.group(1), m.group(2).split('#')[0].strip().strip('"\'')
    return None
hdr = find_header()
if hdr is None:
    lines = ['model:', '  provider: kimi-coding', '  default: kimi-for-coding', ''] + lines
    hdr = 0
    changed.append('block-inserted')
end = block_end(hdr)
p = find_key(hdr, end, 'provider')
if p:
    if p[2] != 'kimi-coding':
        lines[p[0]] = p[1] + 'provider: kimi-coding'
        changed.append('provider')
else:
    lines.insert(hdr + 1, '  provider: kimi-coding')
    changed.append('provider-inserted')
end = block_end(hdr)
d = find_key(hdr, end, 'default')
if d:
    if d[2] != 'kimi-for-coding':
        lines[d[0]] = d[1] + 'default: kimi-for-coding'
        changed.append('default')
else:
    p = find_key(hdr, end, 'provider')
    lines.insert(p[0] + 1, p[1] + 'default: kimi-for-coding')
    changed.append('default-inserted')
end = block_end(hdr)
a = find_key(hdr, end, 'model')
if a and a[2] != 'kimi-for-coding':
    lines[a[0]] = a[1] + 'model: kimi-for-coding'
    changed.append('alias-model')
with open(dst, 'w', encoding='utf-8') as f:
    f.write('\n'.join(lines))
print(','.join(changed) if changed else 'none')
PYEOF
)"
  PY_RC=$?
  if [ ${PY_RC} -ne 0 ]; then
    note "config edit FAILED (python rc=${PY_RC}); config untouched."
    rm -f "${TMP_CFG}"
  else
    if [ "${CFG_CHANGED}" != "none" ]; then
      cat "${TMP_CFG}" > "${CONFIG}" && note "config changed: ${CFG_CHANGED}" \
        || note "config write FAILED; restore from backup."
    else
      note "config already correct; unchanged."
    fi
    rm -f "${TMP_CFG}"
    echo "--- model section (active lines, masked) ---"
    awk '
      /^model:[[:space:]]*(#.*)?$/ { inm=1; print; next }
      inm==1 && /^[^ \t#]/ { inm=0 }
      inm==1 && !/^[[:space:]]*(#|$)/ { print }
    ' "${CONFIG}" | sed -E "${MASK_SED}"
    if awk '
      /^model:[[:space:]]*(#.*)?$/ { inm=1; next }
      inm==1 && /^[^ \t#]/ { inm=0 }
      inm==1 && /^[[:space:]]*provider[[:space:]]*:/ { p=($0 ~ /kimi-coding/) }
      inm==1 && /^[[:space:]]*default[[:space:]]*:/ { d=($0 ~ /kimi-for-coding/) }
      END { exit !(p && d) }
    ' "${CONFIG}"; then
      CONFIG_MODEL="provider=kimi-coding default=kimi-for-coding"
    else
      CONFIG_MODEL="CHECK-FAILED"
    fi
  fi
fi
note "CONFIG_MODEL=${CONFIG_MODEL}"

# --- STEP 5：auth.json credential pool 修復 ---------------------------------------
note "==> [STEP 5] auth.json credential pool fix (kimi-coding)"
POOL="absent"
if [ ! -f "${AUTH}" ]; then
  note "auth.json absent; nothing to fix."
elif ! command -v python3 >/dev/null 2>&1; then
  note "python3 missing; pool fix skipped."
  POOL="skipped"
else
  TMP_AUTH="$(mktemp)"
  POOL_OUT="$(python3 - "${AUTH}" "${TARGET}" "${TMP_AUTH}" <<'PYEOF'
import json, sys
path, target, dst = sys.argv[1], sys.argv[2], sys.argv[3]
try:
    with open(path, encoding='utf-8') as f:
        data = json.load(f)
except Exception:
    print('POOLRES=parse-error')
    sys.exit(0)
entries = []
def looks_like_entry(d):
    return any(k in d for k in ('base_url', 'exhausted', 'api_key', 'access_token', 'disabled', 'status'))
def walk(o):
    if isinstance(o, dict):
        if str(o.get('provider', '')) == 'kimi-coding' and looks_like_entry(o):
            entries.append(o)
        for k, v in o.items():
            if k == 'kimi-coding':
                if isinstance(v, list):
                    entries.extend(e for e in v if isinstance(e, dict))
                elif isinstance(v, dict) and looks_like_entry(v):
                    entries.append(v)
            walk(v)
    elif isinstance(o, list):
        for v in o:
            walk(v)
walk(data)
seen, uniq = set(), []
for e in entries:
    if id(e) not in seen:
        seen.add(id(e)); uniq.append(e)
entries = uniq
if not entries:
    print('POOLRES=absent')
    sys.exit(0)
changed = False
for e in entries:
    print('ENTRY base_url=%s exhausted=%s' % (e.get('base_url', 'unset'), e.get('exhausted', 'unset')))
    if target and e.get('base_url') != target:
        e['base_url'] = target; changed = True
    for key in list(e.keys()):
        lk = key.lower()
        if 'exhaust' in lk:
            if isinstance(e[key], bool):
                if e[key] is not False:
                    e[key] = False; changed = True
            else:
                del e[key]; changed = True
        elif lk == 'disabled':
            if e[key] is not False:
                e[key] = False; changed = True
        elif lk.startswith('disabled_') or lk == 'retry_after':
            del e[key]; changed = True
        elif lk == 'status' and str(e[key]).lower() in ('exhausted', 'disabled'):
            e[key] = 'active'; changed = True
if changed:
    with open(dst, 'w', encoding='utf-8') as f:
        json.dump(data, f, indent=2, ensure_ascii=False)
        f.write('\n')
    print('POOLRES=fixed')
else:
    print('POOLRES=ok')
PYEOF
)"
  printf '%s\n' "${POOL_OUT}" | grep '^ENTRY' || true
  POOL="$(printf '%s\n' "${POOL_OUT}" | grep '^POOLRES=' | tail -n 1 | cut -d= -f2)"
  [ -n "${POOL}" ] || POOL="error"
  if [ "${POOL}" = "fixed" ]; then
    cat "${TMP_AUTH}" > "${AUTH}" && note "auth.json updated (pool base_url/exhausted fixed)." \
      || note "auth.json write FAILED; restore from backup."
  else
    note "pool status: ${POOL}"
  fi
  rm -f "${TMP_AUTH}"
fi

# 保險：三個檔案 owner 保持 hermes（寫入皆走 cat-back 保 inode，此為雙保險）
chown "${HERMES_USER}:${HERMES_USER}" "${CONFIG}" "${ENVFILE}" 2>/dev/null || true
[ -f "${AUTH}" ] && chown "${HERMES_USER}:${HERMES_USER}" "${AUTH}" 2>/dev/null || true

# --- STEP 6：gateway restart -------------------------------------------------------
note "==> [STEP 6] hermes gateway restart"
if as_hermes 'export PATH="$HOME/.local/bin:$PATH"; hermes gateway restart' >/dev/null 2>&1; then
  note "gateway restart: ok"
else
  note "gateway restart failed; trying stop + start."
  as_hermes 'export PATH="$HOME/.local/bin:$PATH"; hermes gateway stop' >/dev/null 2>&1 || true
  sleep 3
  as_hermes 'export PATH="$HOME/.local/bin:$PATH"; hermes gateway start' >/dev/null 2>&1 \
    && note "gateway start: ok" || note "gateway start FAILED."
fi
sleep 5
GW_OUT="$(as_hermes 'export PATH="$HOME/.local/bin:$PATH"; hermes gateway status' 2>&1)" || true
if printf '%s' "${GW_OUT}" | grep -qi 'running'; then
  GATEWAY="running"
else
  GATEWAY="not-running"
fi
note "GATEWAY=${GATEWAY}"

# --- STEP 7：官方 CLI 驗證 -----------------------------------------------------------
note "==> [STEP 7] CLI test: hermes chat -q \"Reply with OK only\" (timeout 120s)"
CLI_OUT="$(as_hermes 'export PATH="$HOME/.local/bin:$PATH"; timeout 120 hermes chat -q "Reply with OK only" </dev/null' 2>&1)"
CLI_RC=$?
echo "--- chat output (last 5 lines) ---"
printf '%s\n' "${CLI_OUT}" | tail -n 5
echo "--- exit code: ${CLI_RC} ---"
if printf '%s' "${CLI_OUT}" | grep -Eq '(^|[^A-Za-z])OK([^A-Za-z]|$)'; then
  CLI_TEST="PASS"
elif [ ${CLI_RC} -eq 0 ] && ! printf '%s' "${CLI_OUT}" | grep -qi 'error'; then
  CLI_TEST="PASS"
else
  CLI_TEST="FAIL"
fi
note "CLI_TEST=${CLI_TEST}"

# --- H15 SUMMARY（<=10 行，置於最末） -------------------------------------------------
echo "=============== H15 SUMMARY ==============="
echo "KEY_TYPE: ${KEY_TYPE} (target ${TARGET:-none})"
echo "ENV_BASE_URL: ${ENV_BASE_URL}"
echo "CONFIG MODEL: ${CONFIG_MODEL}"
echo "POOL: ${POOL}"
echo "GATEWAY: ${GATEWAY}"
echo "CLI_TEST: ${CLI_TEST}"
echo "H15 DONE"

[END OF FILE]