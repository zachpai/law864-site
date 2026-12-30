#!/usr/bin/env python3
# =============================================================================
# Hermes 用量守衛（董事會附帶條件：用量計數＋每日警示＋硬上限熔斷）
# 計量方式（餘額法）：deepseek／moonshot 以官方餘額 API 計量——
#   日／月花費 = 期初餘額 - 目前餘額（換算 NT$）。期間若有儲值，花費會被低估，
#   請配合供應商後台帳單抽查（見 README）。
# anthropic／none：無可靠的餘額端點 → 不自動計量，本守衛退化為「手動急停」：
#   人工建立 /data/usage-guard/CIRCUIT_OPEN 檔案即可觸發停機＋通知。
# 熔斷動作：寫 CIRCUIT_OPEN 旗標 → TG 通知董事長 → 經 docker socket 停 hermes-app。
# 解除熔斷：刪除旗標檔後 `docker compose up -d hermes`。
# 只用標準函式庫，無外部相依。
# =============================================================================
import http.client
import json
import os
import socket
import sys
import time
import urllib.request
from datetime import datetime, timedelta
from zoneinfo import ZoneInfo

TZ = ZoneInfo(os.environ.get("TZ", "Asia/Taipei"))
DATA_DIR = "/data/usage-guard"
STATE_PATH = os.path.join(DATA_DIR, "state.json")
CIRCUIT_PATH = os.path.join(DATA_DIR, "CIRCUIT_OPEN")
HERMES_CONTAINER = "hermes-app"

POLL = int(os.environ.get("GUARD_POLL_SECONDS", "300"))
ALERT_DAILY = float(os.environ.get("USAGE_DAILY_ALERT_NTD", "300"))
HARD_DAILY = os.environ.get("USAGE_DAILY_HARD_CAP_NTD", "").strip()
HARD_DAILY = float(HARD_DAILY) if HARD_DAILY else None
HARD_MONTHLY = float(os.environ.get("USAGE_MONTHLY_HARD_CAP_NTD", "438"))
FX = os.environ.get("GUARD_NTD_PER_UNIT", "").strip()
FX = float(FX) if FX else None

BOT_TOKEN = os.environ.get("TELEGRAM_BOT_TOKEN", "").strip()
ALLOWED = [x.strip() for x in os.environ.get("TELEGRAM_ALLOWED_USER_IDS", "").split(",") if x.strip()]
BRAIN_KEY = os.environ.get("BRAIN_API_KEY", "").strip()
BASE_URL = os.environ.get("BRAIN_BASE_URL", "").strip()


def log(msg):
    print(f"[usage-guard {datetime.now(TZ).isoformat(timespec='seconds')}] {msg}", flush=True)


def detect_provider():
    p = os.environ.get("BRAIN_USAGE_PROVIDER", "auto").strip().lower()
    if p != "auto":
        return p
    if "deepseek" in BASE_URL:
        return "deepseek"
    if "moonshot" in BASE_URL:
        return "moonshot"
    if "anthropic" in BASE_URL:
        return "anthropic"
    return "none"


PROVIDER = detect_provider()


def fetch_balance():
    """回傳帳戶可用餘額（供應商幣別），失敗或不支援回傳 None。"""
    if PROVIDER == "deepseek":
        url, parse = "https://api.deepseek.com/user/balance", _parse_deepseek
    elif PROVIDER == "moonshot":
        url, parse = "https://api.moonshot.ai/v1/users/me/balance", _parse_moonshot
    else:
        return None
    if not BRAIN_KEY:
        return None
    try:
        req = urllib.request.Request(url, headers={"Authorization": f"Bearer {BRAIN_KEY}"})
        with urllib.request.urlopen(req, timeout=20) as r:
            return parse(json.loads(r.read().decode("utf-8")))
    except Exception as e:  # noqa: BLE001 - 計量失敗不得讓守衛崩潰
        log(f"餘額查詢失敗（{PROVIDER}）：{e}")
        return None


def _parse_deepseek(data):
    infos = data.get("balance_infos") or []
    if not infos:
        return None
    return float(infos[0]["total_balance"])


def _parse_moonshot(data):
    d = data.get("data") or {}
    for k in ("available_balance", "cash_balance"):
        if d.get(k) is not None:
            return float(d[k])
    return None


def tg_alert(text):
    if not BOT_TOKEN or not ALLOWED:
        log(f"（TG 未設定，僅記錄）{text}")
        return
    body = json.dumps({"chat_id": ALLOWED[0], "text": text}).encode("utf-8")
    req = urllib.request.Request(
        f"https://api.telegram.org/bot{BOT_TOKEN}/sendMessage",
        data=body, headers={"Content-Type": "application/json"})
    try:
        urllib.request.urlopen(req, timeout=20).read()
    except Exception as e:  # noqa: BLE001
        log(f"TG 警示送出失敗：{e}")


class DockerSock(http.client.HTTPConnection):
    def connect(self):
        self.sock = socket.socket(socket.AF_UNIX, socket.SOCK_STREAM)
        self.sock.connect("/var/run/docker.sock")


def stop_hermes(reason):
    """寫旗標＋通知＋停容器（socket 不可用時至少完成前兩項）。"""
    os.makedirs(DATA_DIR, exist_ok=True)
    with open(CIRCUIT_PATH, "w", encoding="utf-8") as f:
        f.write(f"{datetime.now(TZ).isoformat(timespec='seconds')} 熔斷：{reason}\n")
    tg_alert(f"⚠️ Hermes 用量熔斷已觸發：{reason}。Hermes 已停止；處理後刪除 CIRCUIT_OPEN 旗標並重啟容器即可恢復。")
    try:
        conn = DockerSock("localhost", timeout=15)
        conn.request("POST", f"/containers/{HERMES_CONTAINER}/stop?t=10")
        resp = conn.getresponse()
        resp.read()
        log(f"已送出停機指令給 {HERMES_CONTAINER}（HTTP {resp.status}）：{reason}")
    except Exception as e:  # noqa: BLE001
        log(f"無法經 docker socket 停機（{e}）；旗標已寫入，hermes 下次啟動會被擋下。")


def load_state():
    try:
        with open(STATE_PATH, encoding="utf-8") as f:
            return json.load(f)
    except Exception:  # noqa: BLE001
        return {}


def save_state(s):
    os.makedirs(DATA_DIR, exist_ok=True)
    tmp = STATE_PATH + ".tmp"
    with open(tmp, "w", encoding="utf-8") as f:
        json.dump(s, f, ensure_ascii=False, indent=2)
    os.replace(tmp, STATE_PATH)


def main():
    if PROVIDER in ("deepseek", "moonshot") and FX is None:
        log("警告：GUARD_NTD_PER_UNIT 未設定，無法換算 NT$，計量停用（僅保留手動急停）。")
    metering = PROVIDER in ("deepseek", "moonshot") and FX is not None and bool(BRAIN_KEY)
    log(f"守衛啟動：provider={PROVIDER}，自動計量={'開' if metering else '關'}，"
        f"日警示 NT${ALERT_DAILY}，日熔斷={HARD_DAILY}，月熔斷 NT${HARD_MONTHLY}")
    while True:
        try:
            # 手動急停：旗標存在且非本守衛所寫的熔斷流程中 → 執行停機一次
            if os.path.exists(CIRCUIT_PATH):
                stop_hermes("偵測到 CIRCUIT_OPEN 旗標（手動急停或先前熔斷）")
                # 避免每輪重複停機：停機後移除自己這輪的觸發改為等待旗標被人工刪除
                while os.path.exists(CIRCUIT_PATH):
                    time.sleep(POLL)
                log("CIRCUIT_OPEN 已被移除，恢復監控。")
                continue
            if metering:
                bal = fetch_balance()
                if bal is not None:
                    now = datetime.now(TZ)
                    day_key, month_key = now.strftime("%Y-%m-%d"), now.strftime("%Y-%m")
                    s = load_state()
                    if s.get("day") != day_key:
                        s.update(day=day_key, day_start_balance=bal, alert_sent_day=False)
                    if s.get("month") != month_key:
                        s.update(month=month_key, month_start_balance=bal)
                    s.setdefault("day_start_balance", bal)
                    s.setdefault("month_start_balance", bal)
                    day_spend = max(0.0, (s["day_start_balance"] - bal) * FX)
                    month_spend = max(0.0, (s["month_start_balance"] - bal) * FX)
                    s.update(last_balance=bal, day_spend_ntd=round(day_spend, 2),
                             month_spend_ntd=round(month_spend, 2),
                             updated_at=now.isoformat(timespec="seconds"))
                    save_state(s)
                    if HARD_DAILY is not None and day_spend >= HARD_DAILY:
                        stop_hermes(f"單日花費 NT${day_spend:.0f} 已達日硬上限 NT${HARD_DAILY:.0f}")
                        continue
                    if month_spend >= HARD_MONTHLY:
                        stop_hermes(f"單月花費 NT${month_spend:.0f} 已達月硬上限 NT${HARD_MONTHLY:.0f}")
                        continue
                    if day_spend >= ALERT_DAILY and not s.get("alert_sent_day"):
                        tg_alert(f"⚠️ Hermes 大腦用量警示：今日已花費約 NT${day_spend:.0f}（警示值 NT${ALERT_DAILY:.0f}），本月累計約 NT${month_spend:.0f}／上限 NT${HARD_MONTHLY:.0f}。")
                        s["alert_sent_day"] = True
                        save_state(s)
        except Exception as e:  # noqa: BLE001 - 守衛本體不因單輪錯誤退出
            log(f"本輪監控錯誤（下一輪續試）：{e}")
        time.sleep(POLL)


if __name__ == "__main__":
    sys.exit(main())
