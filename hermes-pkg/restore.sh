#!/usr/bin/env bash
# Hermes 還原／一鍵轉移（在「已解開備份包」的資料夾內執行，或在本資料夾直接執行）：
#  1. 確認 docker compose 可用  2. 檢查 .env 必填欄位  3. 修正 data/ 權限  4. up -d
# 轉移後通常免改設定；只有換主機 IP／網域時改手機端 SSH 連線位址，
# 換大腦供應時改 .env 三行（BRAIN_BASE_URL／BRAIN_API_KEY／BRAIN_MODEL）。
set -euo pipefail
cd "$(dirname "$0")"

command -v docker >/dev/null 2>&1 || { echo "本機尚無 Docker，請先跑 hermes-deploy-v2.sh 或自行安裝 Docker。" >&2; exit 1; }
docker compose version >/dev/null 2>&1 || { echo "缺 docker compose plugin。" >&2; exit 1; }

[ -f .env ] || { echo ".env 不存在：請由 .env.example 複製並填值後再跑。" >&2; exit 1; }
chmod 600 .env
MISSING=""
for var in BRAIN_BASE_URL BRAIN_API_KEY BRAIN_MODEL TELEGRAM_BOT_TOKEN TELEGRAM_ALLOWED_USER_IDS; do
  grep -Eq "^${var}=.+" .env || MISSING="${MISSING} ${var}"
done
[ -z "${MISSING}" ] || { echo ".env 尚未填妥：${MISSING}" >&2; exit 1; }

mkdir -p data
# 容器內 hermes 為 uid 1000；有 root/sudo 時自動修正，否則提示。
if [ "$(id -u)" -eq 0 ]; then
  chown -R 1000:1000 data
elif command -v sudo >/dev/null 2>&1; then
  sudo chown -R 1000:1000 data || echo "!! data/ 權限修正失敗，請手動 chown -R 1000:1000 data"
fi

docker compose up -d
docker compose ps
echo "還原完成。驗收：TG 對 bot 發訊息應有回覆（清單詳見 README-施工步驟.md）。"
