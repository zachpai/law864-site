#!/usr/bin/env bash
# =============================================================================
# hermes-run.sh — VPS 端一鍵施工入口（以 root 執行）
# 從 https://pailaw.tw 抓取部署包與主部署腳本，然後執行主部署腳本。
# 任一檔案下載失敗即停，不會帶著缺件繼續施工。
# =============================================================================
set -eu

BASE_URL="https://pailaw.tw"
BUILD_DIR="/root/hermes-build"
PKG_DIR="${BUILD_DIR}/hermes"
LOG_FILE="/root/hermes-deploy.log"

fetch() {
  # fetch <url-path> <dest>
  local src="$1" dest="$2"
  echo "下載 ${BASE_URL}/${src} → ${dest}"
  if ! curl -fsSL "${BASE_URL}/${src}" -o "${dest}"; then
    echo "錯誤：下載失敗 ${BASE_URL}/${src}，施工中止。" >&2
    exit 1
  fi
}

echo "=== Hermes 部署包下載 ==="
mkdir -p "${PKG_DIR}/usage-guard"

fetch "hermes-pkg/docker-compose.yml"    "${PKG_DIR}/docker-compose.yml"
fetch "hermes-pkg/Dockerfile"            "${PKG_DIR}/Dockerfile"
fetch "hermes-pkg/entrypoint.sh"         "${PKG_DIR}/entrypoint.sh"
fetch "hermes-pkg/backup.sh"             "${PKG_DIR}/backup.sh"
fetch "hermes-pkg/restore.sh"            "${PKG_DIR}/restore.sh"
fetch "hermes-pkg/.env.example"          "${PKG_DIR}/.env.example"
fetch "hermes-pkg/usage-guard/guard.py"  "${PKG_DIR}/usage-guard/guard.py"
fetch "hermes-deploy.sh"                 "${BUILD_DIR}/hermes-deploy.sh"

chmod +x "${PKG_DIR}/entrypoint.sh" "${PKG_DIR}/backup.sh" "${PKG_DIR}/restore.sh" "${BUILD_DIR}/hermes-deploy.sh" || true

echo "=== 開始執行主部署腳本（紀錄寫入 ${LOG_FILE}）==="
bash "${BUILD_DIR}/hermes-deploy.sh" 2>&1 | tee "${LOG_FILE}"
