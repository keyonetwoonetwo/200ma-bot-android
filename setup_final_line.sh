#!/data/data/com.termux/files/usr/bin/sh

# === 1. 패키지 설치 ===
echo "--- 패키지 설치를 시작합니다 ---"
pkg update -y
# matplotlib과 필수 의존성을 pkg로 한 번에 설치
pkg install -y python cronie python-pip matplotlib
command -v pip >/dev/null 2>&1 || pkg install -y python-pip
export PATH=$PREFIX/bin:$PATH

# 나머지 파이썬 라이브러리 설치
pip install --quiet --no-input requests pytz holidays

# === 2. 사용자 정보 입력받기 ===
echo "--- 텔레그램 정보를 입력하세요 ---"
printf "텔레그램 봇 KEY를 입력한 후 엔터를 누르세요: "
read -r BOT_KEY

printf "텔레그램 ID를 입력한 후 엔터를 누르세요: "
read -r CHAT_ID

echo "--- 사용할 종목 코드를 입력하세요 ---"
printf "[1/4] 메인 티커 (예: TQQQ, QLD): "
read -r TICKER_MAIN
TICKER_MAIN=$(echo "$TICKER_MAIN" | tr '[:lower:]' '[:upper:]' | xargs)

printf "[2/4] 기준선이 될 티커 (예: TQQQ, QLD): "
read -r TICKER_LINE
TICKER_LINE=$(echo "$TICKER_LINE" | tr '[:lower:]' '[:upper:]' | xargs)

printf "[3/4] 안전 자산 코드 (예: SGOV, USFR): "
read -r TICKER_RISK_OFF
TICKER_RISK_OFF=$(echo "$TICKER_RISK_OFF" | tr '[:lower:]' '[:upper:]' | xargs)

printf "[4/4] 추가 매수 자산 코드 (예: SPYM, VOO): "
read -r TICKER_RISK_ON
TICKER_RISK_ON=$(echo "$TICKER_RISK_ON" | tr '[:lower:]' '[:upper:]' | xargs)

# === 3. 파이썬 파일 자동 생성 ===
echo "--- $TICKER_MAIN.py 파일을 생성합니다 ---"
cat << EOF > "$HOME/$TICKER_MAIN.py"
#!/data/data/com.termux/files/usr/bin/python
# -*- coding: utf-8 -*-

import os
import time
import pytz
import requests
import holidays
import matplotlib
# 화면이 없는 Termux 환경에서 그래프를 그리기 위한 설정
matplotlib.use('Agg')
import matplotlib.pyplot as plt
import matplotlib.dates as mdates
from datetime import datetime, timedelta, date

# =========================
# 환경설정 / 상수
# =========================
TELEGRAM_TOKEN = "$BOT_KEY"
CHAT_ID = "$CHAT_ID"

TICKER_MAIN = "$TICKER_MAIN"
TICKER_LINE = "$TICKER_LINE"
TICKER_RISK_OFF = "$TICKER_RISK_OFF"
TICKER_RISK_ON = "$TICKER_RISK_ON"

MAX_RETRIES = 180
SLEEP_BASE = 10
SLEEP_CAP = 60
SLEEP_FIXED = 17

PREV_FILE = "/data/data/com.termux/files/home/prev_conditions_$TICKER_MAIN.txt"
CHART_FILE = "/data/data/com.termux/files/home/chart_$TICKER_MAIN.png"
os.makedirs(os.path.dirname(PREV_FILE), exist_ok=True)

EST = pytz.timezone('US/Eastern')

# =========================
# 공통 유틸
# =========================
session = requests.Session()
session.headers.update({'User-Agent': 'Mozilla/5.0'})

def tz_label(dt_est: datetime) -> str:
    return "EDT" if dt_est.dst() != timedelta(0) else "EST"

def send_telegram(html_text: str, photo_path: str = None) -> None:
    """텍스트와 이미지를 함께 전송합니다."""
    url_msg = f"https://api.telegram.org/bot{TELEGRAM_TOKEN}/sendMessage"
    url_photo = f"https://api.telegram.org/bot{TELEGRAM_TOKEN}/sendPhoto"
    
    try:
        # 이미지가 있고 파일이 실제로 존재하면 사진 전송
        if photo_path and os.path.exists(photo_path):
            with open(photo_path, 'rb') as f:
                resp = session.post(
                    url_photo,
                    data={"chat_id": CHAT_ID, "caption": html_text, "parse_mode": "HTML"},
                    files={"photo": f},
                    timeout=20
                )
        else:
            # 이미지가 없으면 텍스트만 전송
            resp = session.post(
                url_msg,
                data={"chat_id": CHAT_ID, "text": html_text, "parse_mode": "HTML"},
                timeout=10
            )

        if not resp.ok:
            print(f"텔레그램 전송 오류: {resp.status_code} {resp.text[:200]}")
        else:
            print("텔레그램 전송 성공!")
            
    except Exception as e:
        print(f"텔레그램 전송 실패: {e}")

def get_prev_conditions():
    try:
        with open(PREV_FILE, 'r') as f:
            parts = f.read().strip().split(',')
            if len(parts) == 3:
                # 수정됨: 
                # parts[2] (지난번 실행의 오늘) -> 이번 실행의 어제
                # parts[1] (지난번 실행의 어제) -> 이번 실행의 그저께
                return int(parts[2]), int(parts[1])
    except (FileNotFoundError, IOError, ValueError):
        pass
    return 0, 0

def save_prev_conditions(today_cond, yesterday_cond, day_before_cond):
    try:
        with open(PREV_FILE, 'w') as f:
            f.write(f"{day_before_cond},{yesterday_cond},{today_cond}")
    except (IOError, OSError) as e:
        print(f"경고: 이전 상태 파일 저장 실패 - {e}")

def cond_to_msg(cond):
    if cond == 1: return f"전량 {TICKER_RISK_OFF}"
    if cond == 2: return f"{TICKER_RISK_OFF} → {TICKER_MAIN}"
    if cond == 3: return f"{TICKER_MAIN} 유지 + {TICKER_RISK_ON} 매수"
    return "알 수 없음"

# =========================
# 그래프 그리기 함수
# =========================
def draw_chart(dates, closes, ma_vals, ma5_vals, ticker):
    try:
        # 최근 200일치만 슬라이싱 (데이터가 충분할 때)
        if len(dates) > 200:
            view_dates = dates[-200:]
            view_closes = closes[-200:]
            view_ma = ma_vals[-200:]
            view_ma5 = ma5_vals[-200:]
        else:
            view_dates, view_closes, view_ma, view_ma5 = dates, closes, ma_vals, ma5_vals

        # 차트 설정
        plt.figure(figsize=(10, 6))
        
        # 1. 종가 (파란색 실선)
        plt.plot(view_dates, view_closes, label='Close', color='#1f77b4', linewidth=1.5)
        
        # 2. 200일 이동평균 (주황색 실선)
        plt.plot(view_dates, view_ma, label='200 MA', color='#ff7f0e', linewidth=2)
        
        # 3. 200MA + 5% (빨간색 점선)
        plt.plot(view_dates, view_ma5, label='200 MA + 5%', color='red', linestyle='--', alpha=0.7)

        # 스타일 꾸미기
        plt.title(f"{ticker} Daily Chart (Last 200 Days)")
        plt.grid(True, linestyle='--', alpha=0.5)
        plt.legend()
        
        # 날짜 포맷
        plt.gca().xaxis.set_major_formatter(mdates.DateFormatter('%Y-%m'))
        plt.gcf().autofmt_xdate()

        # 저장
        plt.savefig(CHART_FILE)
        plt.close()
        print(f"차트 생성 완료: {CHART_FILE}")
        return True
    except Exception as e:
        print(f"차트 그리기 실패: {e}")
        return False

# =========================
# 조기폐장 / 날짜 체크
# =========================
def get_nyse_close_hour(est_date: date) -> int:
    y = est_date.year
    wk = est_date.weekday()
    tg = date(y, 11, 1) + timedelta(days=(3 - date(y,11,1).weekday()) % 7 + 21)
    if est_date == tg + timedelta(days=1): return 13
    if est_date.month == 12 and est_date.day == 24 and wk < 5: return 13
    if est_date.month == 7 and est_date.day == 3 and 1 <= date(y,7,4).weekday() <= 4: return 13
    return 16

now = datetime.now(EST)
today_date = now.date()
weekday = now.weekday()

try:
    us_holidays = holidays.NYSE(years={now.year, now.year + 1})
except Exception:
    us_holidays = holidays.US(years={now.year, now.year + 1})

if weekday >= 5:
    print(f"[{now:%Y-%m-%d}] 미국 시장 휴장(주말) → 종료")
    raise SystemExit(0)
if today_date in us_holidays:
    print(f"[{now:%Y-%m-%d}] 미국 시장 휴장({us_holidays.get(today_date)}) → 종료")
    raise SystemExit(0)

close_hour = get_nyse_close_hour(today_date)
print(f"오늘 마감 시간: {close_hour}:00 {tz_label(now)}")

# === [여기부터 추가하세요] ===
# 지금 16시 넘어서(예: 16시) 실행됐는데, 마감 시간이 13시였다면? -> 이미 아까 했으니 종료
if now.hour >= 16 and close_hour == 13:
    print(f"[{now:%H:%M}] 오늘은 조기 폐장(13:00)일입니다. 16시 스케줄은 건너뜁니다.")
    raise SystemExit(0)
# === [여기까지 추가하세요] ===

target = now.replace(hour=close_hour, minute=4, second=0, microsecond=0)

if now < target:
    wait_seconds = int((target - now).total_seconds())
    
    # [추가된 부분] 대기 시간이 1시간(3600초) 이상이면, 기다리지 않고 쿨하게 종료
    if wait_seconds > 3600:
        print(f"장 마감({close_hour}:04)까지 시간이 많이 남았습니다. 16시 스케줄에 다시 실행합니다.")
        raise SystemExit(0)

    print(f"{close_hour}:04 {tz_label(now)}(장 마감)까지 {wait_seconds}초 대기...")
    time.sleep(wait_seconds)

print(f"장 마감. {TICKER_LINE} 데이터 폴링 시작...")

# =========================
# Yahoo 데이터 가져오기
# =========================
final_time_str = ""
close = ma = ma5 = None
data_found = False
chart_ready = False

for retries in range(MAX_RETRIES):
    try:
        # 데이터는 넉넉하게 400일 전부터 가져옴 (200MA 계산용)
        resp = session.get(
            f"https://query1.finance.yahoo.com/v8/finance/chart/{TICKER_LINE}",
            params={
                "period1": int((datetime.now(EST) - timedelta(days=1000)).timestamp()),
                "period2": int(datetime.now(EST).timestamp()),
                "interval": "1d",
                "includeAdjustedClose": "true"
            },
            timeout=10
        ).json()

        result = resp.get("chart", {}).get("result", [])
        if not result:
            raise ValueError("chart.result 없음")

        ts = result[0]["timestamp"]
        closes = result[0]["indicators"]["quote"][0]["close"]
        latest = datetime.fromtimestamp(ts[-1], tz=EST).date()

        if latest != today_date:
            print(f"...아직 어제({latest}). {SLEEP_FIXED}초 후 재시도")
            time.sleep(SLEEP_FIXED)
            continue
        if closes[-1] is None:
            print(f"...종가 None. {SLEEP_FIXED}초 후 재시도")
            time.sleep(SLEEP_FIXED)
            continue

        final_time_str = datetime.now(EST).strftime("%H:%M:%S")
        print(f"[{final_time_str}] 데이터 업데이트 완료")

        # --- 데이터 가공 ---
        valid_dates = []
        valid_closes = []
        
        # None 값 제거 및 날짜 변환
        for t, c in zip(ts, closes):
            if c is not None:
                valid_dates.append(datetime.fromtimestamp(t, tz=EST))
                valid_closes.append(float(c))

        if len(valid_closes) < 200:
            print("데이터 부족(200일 미만)으로 계산 불가")
            raise ValueError("Data insufficient")

        # 최신 종가 및 MA 계산
        close = valid_closes[-1]
        
        # 200일 이동평균선 배열 만들기 (그래프용)
        # 단순 이동평균 계산 (속도를 위해 수동 구현)
        ma_list = []
        ma5_list = []
        
        for i in range(len(valid_closes)):
            if i < 199:
                ma_list.append(None) # 앞부분은 계산 불가
                ma5_list.append(None)
            else:
                # i-199 부터 i까지 (200개) 평균
                window = valid_closes[i-199 : i+1]
                val = sum(window) / 200.0
                ma_list.append(val)
                ma5_list.append(val * 1.05)

        ma = ma_list[-1]
        ma5 = ma5_list[-1]
        
        # 차트 그리기 (최근 200일치만)
        chart_ready = draw_chart(valid_dates, valid_closes, ma_list, ma5_list, TICKER_MAIN)
        
        data_found = True
        break

    except Exception as e:
        s = min(SLEEP_BASE * (1.2 ** retries), SLEEP_CAP)
        print(f"오류: {e} → {int(s)}초 후 재시도")
        time.sleep(s)

# =========================
# 전략 판단 / 저장
# =========================
yesterday_cond, day_before_cond = get_prev_conditions()
today_cond = 0
msg = ""

if not data_found or close is None:
    msg = "<b>[오류]</b>\n데이터 수집 실패"
    today_cond = yesterday_cond
else:
    if close <= ma:
        today_cond = 1
        msg = f"전량 {TICKER_RISK_OFF}" if yesterday_cond != 1 else f"{TICKER_RISK_OFF} 유지"
    elif ma < close <= ma5:
        today_cond = 2
        if yesterday_cond == 1:
            msg = f"{TICKER_RISK_OFF} 대기"
        else:
            msg = f"{TICKER_RISK_OFF} → {TICKER_MAIN}"
    else:
        today_cond = 3
        msg = f"{TICKER_MAIN} 유지 + {TICKER_RISK_ON} 매수"

    save_prev_conditions(today_cond, yesterday_cond, day_before_cond)

# =========================
# 텔레그램 전송
# =========================
label = tz_label(datetime.now(EST))
if not data_found or close is None:
    details = (
        f"<b>{TICKER_MAIN} 전략 | {TICKER_LINE} 200MA 기준 (실패)</b>\n\n"
        f"<b>{msg}</b>\n"
        f"D-1: {cond_to_msg(yesterday_cond)}\n"
        f"D-2: {cond_to_msg(day_before_cond)}\n"
    )
else:
    details = (
        f"<b>{TICKER_MAIN} 200MA 전략 | {TICKER_LINE} 200MA 기준 ({final_time_str} {label})</b>\n\n"
        f"<b>{msg}</b>\n\n"
        f"<b>--- 데이터 ---</b>\n"
        f"{TICKER_LINE} 종가: \${close:.2f}\n"
        f"200MA: \${ma:.2f}\n"
        f"MA+5%: \${ma5:.2f}\n"
        f"D-1: {cond_to_msg(yesterday_cond)}\n"
        f"D-2: {cond_to_msg(day_before_cond)}\n"
    )

# 이미지가 생성되었으면 이미지와 함께, 아니면 텍스트만 전송
photo_to_send = CHART_FILE if chart_ready else None
send_telegram(details, photo_to_send)
EOF

# 파이썬 파일 권한 설정
chmod +x "$HOME/$TICKER_MAIN.py"

# === 4. 자동 실행 설정 ===
echo "--- 자동 실행 설정을 진행합니다 ---"
(crontab -l 2>/dev/null; echo ""; echo "CRON_TZ=US/Eastern"; echo "4 13,16 * * * $HOME/$TICKER_MAIN.py >> $HOME/$TICKER_MAIN.log 2>&1") | crontab -


# 부팅 시 자동 시작 설정
mkdir -p "$HOME/.termux/boot"
cat > "$HOME/.termux/boot/start_crond" <<'EOS'
#!/data/data/com.termux/files/usr/bin/sh
crond
EOS
chmod +x "$HOME/.termux/boot/start_crond"

# crond 즉시 실행
crond

# === 5. 테스트 실행 ===
echo ""
echo "=================================="
echo "    즉시 테스트 실행 및 차트 전송    "
echo "=================================="
echo "※ 지금 데이터를 가져와서 차트를 그리고 텔레그램으로 보냅니다."

python "$HOME/$TICKER_MAIN.py"

echo ""
echo "완료되었습니다! 텔레그램으로 차트가 도착했는지 확인해보세요."
echo "('데이터 부족' 오류가 뜨더라도 장 시작 후 데이터가 쌓이면 정상 작동합니다)"