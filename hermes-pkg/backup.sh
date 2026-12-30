#!/usr/bin/env bash
# Hermes 整包備份：把本資料夾（compose＋Dockerfile＋.env＋data/ 全部狀態）
# 打包成 hermes-backup-<日期時間>.tar.gz 並印出 sha256。
# 注意：包內含 .env 秘密與全部記憶資料，視同機密檔案保存（建議再加密後異地存放）。
set -euo pipefail
cd "$(dirname "$0")"
OUT="../hermes-backup-$(date +%Y%m%d-%H%M%S).tar.gz"
tar czf "${OUT}" .
echo "備份完成：$(cd .. && pwd)/${OUT#../}"
sha256sum "${OUT}"
echo "還原：把本包解到新主機任意目錄 → 執行 restore.sh → docker compose up -d"
