#!/usr/bin/env bash
# Hermes 容器 entrypoint：
#  1. 熔斷檢查：data/usage-guard/CIRCUIT_OPEN 存在 → 拒絕啟動（用量硬上限已觸發）。
#  2. 把 compose 傳入的秘密環境變數寫進 ~/.hermes/.env（Hermes 原生讀取處）。
#  3. 依 BRAIN_BASE_URL／BRAIN_MODEL 把 config.yaml 的 model 段指向單一供應直連。
#  4. DEIDENTIFY_GATE=on 時放入去識別化常駐指令（skills，不覆蓋既有版本）。
#  5. exec hermes（子指令由 compose command 提供）。
set -euo pipefail

HERMES_DIR="${HOME}/.hermes"
mkdir -p "${HERMES_DIR}"

# --- 1. 熔斷閘門 ---------------------------------------------------------------
CIRCUIT_FILE="${HERMES_DIR}/usage-guard/CIRCUIT_OPEN"
if [ -f "${CIRCUIT_FILE}" ]; then
  echo "!! 用量熔斷中，拒絕啟動。熔斷紀錄：" >&2
  cat "${CIRCUIT_FILE}" >&2
  echo "!! 處理完畢後刪除該旗標檔並重啟容器即可恢復。" >&2
  exit 1
fi

# --- 2. 同步秘密到 ~/.hermes/.env（只管理下列鍵，其餘行保留） -----------------
ENV_FILE="${HERMES_DIR}/.env"
touch "${ENV_FILE}"
chmod 600 "${ENV_FILE}"
sync_env() {
  local key="$1" val="${2:-}"
  [ -n "${val}" ] || return 0
  grep -v "^${key}=" "${ENV_FILE}" > "${ENV_FILE}.tmp" || true
  echo "${key}=${val}" >> "${ENV_FILE}.tmp"
  mv "${ENV_FILE}.tmp" "${ENV_FILE}"
  chmod 600 "${ENV_FILE}"
}
sync_env BRAIN_API_KEY "${BRAIN_API_KEY:-}"
sync_env TELEGRAM_BOT_TOKEN "${TELEGRAM_BOT_TOKEN:-}"
sync_env TELEGRAM_ALLOWED_USER_IDS "${TELEGRAM_ALLOWED_USER_IDS:-}"

# --- 3. 渲染 config.yaml 的 model 段（單一供應直連） ---------------------------
if [ -n "${BRAIN_BASE_URL:-}" ] && [ -n "${BRAIN_MODEL:-}" ]; then
  python3 - "${HERMES_DIR}/config.yaml" "${BRAIN_BASE_URL}" "${BRAIN_MODEL}" <<'PYEOF'
import sys, os
path, base_url, model = sys.argv[1], sys.argv[2], sys.argv[3]
lines = []
if os.path.exists(path):
    with open(path, encoding="utf-8") as f:
        lines = f.read().splitlines()
block = [
    "model:",
    "  provider: custom",
    f"  base_url: {base_url}",
    f"  model: \"{model}\"",
    "  api_key_env: BRAIN_API_KEY",
]
out, i, done = [], 0, False
while i < len(lines):
    if not done and lines[i].startswith("model:") and not lines[i].startswith("model: "):
        # 跳過舊 model 段（吃掉其縮排行），換上新段
        i += 1
        while i < len(lines) and (lines[i].startswith(" ") or lines[i].strip() == ""):
            i += 1
        out.extend(block)
        done = True
        continue
    out.append(lines[i])
    i += 1
if not done:
    out = block + out
with open(path, "w", encoding="utf-8") as f:
    f.write("\n".join(out) + "\n")
print(f"config.yaml model 段已指向 {base_url} / {model}")
PYEOF
else
  echo "!! BRAIN_BASE_URL 或 BRAIN_MODEL 未設定，沿用既有 config.yaml（大腦人選待決議時屬正常）。"
fi

# --- 4. 去識別化常駐指令（提示層閘門） ----------------------------------------
if [ "${DEIDENTIFY_GATE:-off}" = "on" ]; then
  SKILL_DIR="${HERMES_DIR}/skills/deidentify-gate"
  if [ ! -f "${SKILL_DIR}/SKILL.md" ]; then
    mkdir -p "${SKILL_DIR}"
    cat > "${SKILL_DIR}/SKILL.md" <<'EOF'
# 常駐規則：法律資料去識別化閘門（董事會附帶條件，2026-12-30）
- 任何法律資料在送往大腦 API 或對外傳輸前，先去識別化：當事人姓名改代號
  （如 甲方A、當事人甲）、身分證字號／電話／地址遮罩、案號以代稱表示；
  對照表只留在本機，不隨資料送出。
- 完整客戶檔案不經 Telegram 傳輸；Telegram 只傳指令、狀態與去識別化摘要。
- 回覆彙整時在本機還原代號；不確定是否敏感時，一律先去識別化再處理。
EOF
    echo "去識別化常駐指令已放入 skills/deidentify-gate/。"
  fi
fi

# --- 5. 啟動 -------------------------------------------------------------------
exec hermes "$@"
