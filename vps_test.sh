#!/usr/bin/env bash
# VPS Test: железо + IP + сеть + YouTube + сервисы.
# Тихий режим. Итоговый отчёт в конце.

LOG="/root/vps_test_$(date +%Y%m%d_%H%M%S).log"
: > "$LOG"
log() { echo "$*" >> "$LOG"; }

echo "Тестирование VPS запущено. Лог: $LOG"
echo "Полный отчёт в конце (5–7 минут)."
echo ""

have() { command -v "$1" >/dev/null 2>&1; }

install_pkg() {
    local pkg="$1"
    if ! have "$pkg"; then
        log "Устанавливаю $pkg..."
        apt-get update -qq >> "$LOG" 2>&1
        apt-get install -y -qq "$pkg" >> "$LOG" 2>&1
    fi
}

# ═════════ 1/6. yt-dlp ═════════
printf "[1/6] Проверка yt-dlp... "
if ! have yt-dlp; then
    log "Устанавливаю yt-dlp..."
    curl -sL https://github.com/yt-dlp/yt-dlp/releases/latest/download/yt-dlp \
        -o /usr/local/bin/yt-dlp >> "$LOG" 2>&1
    chmod a+rx /usr/local/bin/yt-dlp
fi
echo "OK"

# ═════════ 2/6. Сеть (iperf3) ═════════
printf "[2/6] Сеть (iperf3, несколько локаций)... "
install_pkg iperf3

IPERF_SERVERS=(
    "Лондон, UK|speedtest.clouvider.net|5200"
    "Амстердам, NL|iperf-ams-nl.eranium.net|5201"
    "Амстердам, NL (WS)|iperf.worldstream.nl|5201"
    "Франкфурт, DE|speedtest.wtnet.de|5201"
    "Париж, FR|ping.online.net|5200"
    "Варшава, PL|speedtest.pl|5201"
    "Ташкент, UZ|speedtest.uztelecom.uz|5200"
    "Сингапур, SG|speedtest.sin1.leaseweb.com|5200"
    "Лос-Анджелес, US|la.speedtest.clouvider.net|5201"
    "Нью-Йорк, US|speedtest.nyc1.leaseweb.com|5200"
)

IPERF_RESULTS=()
for entry in "${IPERF_SERVERS[@]}"; do
    IFS='|' read -r label host port <<< "$entry"
    log "=== iperf3: $label ($host:$port) ==="
    SEND_RAW=$(timeout 20 iperf3 -c "$host" -p "$port" -t 5 -P 1 -f m 2>&1 | grep "sender" | tail -1)
    if [ -z "$SEND_RAW" ]; then
        IPERF_RESULTS+=("$label|timeout|-|-|-")
        log "  timeout"
        continue
    fi
    SEND=$(echo "$SEND_RAW" | grep -oE '[0-9.]+ [MGK]?bits/sec' | head -1)
    RECV_RAW=$(timeout 20 iperf3 -c "$host" -p "$port" -t 5 -P 1 -R -f m 2>&1 | grep "sender" | tail -1)
    RECV=$(echo "$RECV_RAW" | grep -oE '[0-9.]+ [MGK]?bits/sec' | head -1)
    PING=$(ping -c 3 -W 2 "$host" 2>/dev/null | grep -oE 'time=[0-9.]+ ms' | tail -1 | cut -d= -f2)
    IPERF_RESULTS+=("$label|${SEND:-n/a}|${RECV:-n/a}|${PING:-n/a}")
    log "  send=$SEND recv=$RECV ping=$PING"
done
echo "OK"

# ═════════ 3/6. YouTube ═════════
printf "[3/6] YouTube (1 и 3 потока)... "
YT_URL="https://www.youtube.com/watch?v=dQw4w9WgXcQ"
YT_FMT="137"
YT_ACCESS="НЕТ"
YT_SINGLE_MBS=0
YT_PARALLEL_MBS=0
YT_SINGLE_STR="n/a"

if yt-dlp --simulate --no-warnings "$YT_URL" >> "$LOG" 2>&1; then
    YT_ACCESS="ДА"
    S_OUT=$(timeout 600 yt-dlp -f "$YT_FMT" --no-part -o /dev/null "$YT_URL" 2>&1)
    echo "$S_OUT" >> "$LOG"
    YT_SINGLE_STR=$(echo "$S_OUT" | grep -oE 'at [0-9.]+ ?[KMG]iB/s' | tail -1 | sed 's/^at *//')
    [ -z "$YT_SINGLE_STR" ] && YT_SINGLE_STR="n/a"
    if echo "$YT_SINGLE_STR" | grep -qE '[KMG]iB/s'; then
        v=$(echo "$YT_SINGLE_STR" | grep -oE '[0-9.]+' | head -1)
        u=$(echo "$YT_SINGLE_STR" | grep -oE '[KMG]iB/s' | head -1)
        case "$u" in
            GiB/s) YT_SINGLE_MBS=$(awk "BEGIN{print $v*1024}") ;;
            MiB/s) YT_SINGLE_MBS=$v ;;
            KiB/s) YT_SINGLE_MBS=$(awk "BEGIN{print $v/1024}") ;;
        esac
    fi
    PAR_TMP=$(mktemp)
    for _ in 1 2 3; do
        ( timeout 300 yt-dlp -f "$YT_FMT" --no-part -o /dev/null "$YT_URL" 2>&1 \
            | grep -oE 'at [0-9.]+ ?[KMG]iB/s' | tail -1 | sed 's/^at *//' >> "$PAR_TMP" ) &
    done
    wait
    cat "$PAR_TMP" >> "$LOG"
    while IFS= read -r line; do
        v=$(echo "$line" | grep -oE '[0-9.]+' | head -1)
        u=$(echo "$line" | grep -oE '[KMG]iB/s' | head -1)
        [ -z "$v" ] && continue
        case "$u" in
            GiB/s) m=$(awk "BEGIN{print $v*1024}") ;;
            MiB/s) m=$v ;;
            KiB/s) m=$(awk "BEGIN{print $v/1024}") ;;
            *) continue ;;
        esac
        YT_PARALLEL_MBS=$(awk "BEGIN{print $YT_PARALLEL_MBS + $m}")
    done < "$PAR_TMP"
    rm -f "$PAR_TMP"
    echo "OK — 1: $YT_SINGLE_STR, 3: $(awk "BEGIN{printf \"%.1f\", $YT_PARALLEL_MBS}") MiB/s"
else
    echo "НЕДОСТУПЕН"
fi

# ═════════ 4/6. Железо (CPU / RAM / диск) ═════════
printf "[4/6] Железо (CPU steal, диск latency)... "
STEAL_TMP=$(mktemp)
vmstat 1 60 > "$STEAL_TMP" 2>&1
STEAL_AVG=$(awk 'NR>2 && NF>=17 {sum+=$17; n++} END{if(n>0) printf "%.1f", sum/n; else print "0"}' "$STEAL_TMP")
STEAL_MAX=$(awk 'NR>2 && NF>=17 {if($17>m) m=$17} END{printf "%.0f", m+0}' "$STEAL_TMP")
rm -f "$STEAL_TMP"

install_pkg fio
FIO_TMP=$(mktemp)
fio --name=lat --ioengine=libaio --rw=randread --bs=4k --size=256M --numjobs=1 \
    --iodepth=1 --runtime=10 --time_based --direct=1 > "$FIO_TMP" 2>&1
FIO_P99=$(grep "99.00th=" "$FIO_TMP" | grep -oE '99\.00th=\[[[:space:]]*[0-9]+\]' | grep -oE '[0-9]+' | head -1)
rm -f "$FIO_TMP"
echo "OK"

# ═════════ 5/6. IP-информация ═════════
printf "[5/6] IP-информация... "
MYIP=$(curl -s --max-time 5 https://ifconfig.me 2>/dev/null)
IPINFO=$(curl -s --max-time 10 "https://api.ipapi.is/?q=${MYIP}" 2>/dev/null)
IP_COUNTRY=$(echo "$IPINFO" | grep -oE '"country":"[^"]*"' | head -1 | cut -d'"' -f4)
IP_CITY=$(echo "$IPINFO" | grep -oE '"city":"[^"]*"' | head -1 | cut -d'"' -f4)
IP_ASN=$(echo "$IPINFO" | grep -oE '"asn":[0-9]+' | head -1 | cut -d: -f2)
IP_ORG=$(echo "$IPINFO" | grep -oE '"org":"[^"]*"' | head -1 | cut -d'"' -f4)
IP_TYPE_RAW=$(echo "$IPINFO" | grep -oE '"type":"[^"]*"' | head -1 | cut -d'"' -f4)
case "$IP_TYPE_RAW" in
    hosting) IP_TYPE="Дата-центр (IDC)";;
    isp)     IP_TYPE="Резидентный (ISP)";;
    *)       IP_TYPE="${IP_TYPE_RAW:-неизвестен}";;
esac
echo "OK"

# ═════════ 6/6. Доступ к сервисам ═════════
printf "[6/6] Доступ к сервисам... "
SERVICES=(
    "Netflix|https://www.netflix.com"
    "TikTok|https://www.tiktok.com"
    "Telegram (API)|https://api.telegram.org"
    "Telegram (Web)|https://web.telegram.org"
    "ChatGPT|https://chatgpt.com"
    "Gemini|https://gemini.google.com"
    "Claude|https://claude.ai"
    "Instagram|https://www.instagram.com"
    "Facebook|https://www.facebook.com"
    "X (Twitter)|https://x.com"
    "Discord|https://discord.com"
)
SVC_RESULTS=()
for entry in "${SERVICES[@]}"; do
    IFS='|' read -r name url <<< "$entry"
    start=$(date +%s%3N)
    code=$(curl -sL --max-time 8 -o /dev/null -w "%{http_code}" "$url" 2>/dev/null)
    end=$(date +%s%3N)
    ms=$((end - start))
    log "=== $name ($url): $code, ${ms}ms ==="
    case "$code" in
        200|301|302|307|308) status="✅ Доступен";;
        401|403|451)         status="⚠️ Ограничен ($code)";;
        000|"")              status="❌ Заблокирован";;
        *)                   status="⚠️ Код $code";;
    esac
    SVC_RESULTS+=("$name|$status|${ms} ms")
done
echo "OK"

# ═════════ Системная информация ═════════
CPU_MODEL=$(lscpu | awk -F: '/Model name/ {gsub(/^[ \t]+|[ \t]+$/,"",$2); print $2; exit}')
CPU_CORES=$(nproc)
CPU_MHZ=$(lscpu | awk -F: '/CPU MHz/ {gsub(/^[ \t]+|[ \t]+$/,"",$2); print $2; exit}')
AES_STATUS="❌ Отключён"
lscpu | grep -i '^Flags' | grep -qi aes && AES_STATUS="✅ Включён"
VMX_STATUS="❌ Отключён"
VMX_FLAG=$(lscpu | grep -i '^Flags' | grep -oE 'vmx|svm' | head -1)
[ -n "$VMX_FLAG" ] && VMX_STATUS="✅ Включён ($VMX_FLAG)"
HYPERVISOR=$(lscpu | awk -F: '/Hypervisor vendor/ {gsub(/^[ \t]+|[ \t]+$/,"",$2); print $2; exit}')
RAM_TOTAL=$(free -h | awk '/^Mem:/ {print $2}')
RAM_AVAIL=$(free -h | awk '/^Mem:/ {print $7}')
SWAP_TOTAL=$(free -h | awk '/^Swap:/ {print $2}')
DISK_TOTAL=$(df -h / | awk 'NR==2 {print $2}')
DISK_FREE=$(df -h / | awk 'NR==2 {print $4}')
OS_NAME=$(grep PRETTY_NAME /etc/os-release 2>/dev/null | cut -d= -f2 | tr -d '"')
KERNEL=$(uname -r)

# ═════════ Итоговый отчёт ═════════
echo ""
cat <<EOF

══════════════════════════════════════════════════════════════════
                    ИТОГОВЫЙ ОТЧЁТ О VPS
══════════════════════════════════════════════════════════════════

🖥  ЖЕЛЕЗО
   ─── Процессор ────────────────────────────────────────────────
   Модель     : $CPU_MODEL
   Ядер       : $CPU_CORES
   Частота    : ${CPU_MHZ:-n/a} MHz
   AES-NI     : $AES_STATUS
   VM-x/AMD-V : $VMX_STATUS
   Steal (60с): средний ${STEAL_AVG}% | пиковый ${STEAL_MAX}%

   ─── Память ───────────────────────────────────────────────────
   RAM        : $RAM_TOTAL (доступно $RAM_AVAIL)
   Swap       : $SWAP_TOTAL

   ─── Диск ─────────────────────────────────────────────────────
   Объём      : $DISK_TOTAL (свободно $DISK_FREE)
   Latency P99 (4k randread): ${FIO_P99:-n/a} us

   ─── Система ──────────────────────────────────────────────────
   Гипервизор : ${HYPERVISOR:-bare metal / не определяется}
   ОС         : ${OS_NAME:-неизвестно}
   Ядро       : $KERNEL

🆔  IP-АДРЕС
   Адрес     : ${MYIP:-n/a}
   Тип       : $IP_TYPE
   ASN       : AS${IP_ASN:-n/a}
   Орг.      : ${IP_ORG:-n/a}
   Гео       : ${IP_CITY:-n/a}, ${IP_COUNTRY:-n/a}

🌐  СЕТЬ (iperf3)
EOF

for r in "${IPERF_RESULTS[@]}"; do
    IFS='|' read -r label send recv ping <<< "$r"
    if [ "$send" = "timeout" ]; then
        printf "   • %-22s : ❌ timeout\n" "$label"
    else
        printf "   • %-22s : ↓ %-15s ↑ %-15s ping %s\n" "$label" "$send" "$recv" "$ping"
    fi
done

cat <<EOF

🎬  ДОСТУП К СЕРВИСАМ
   ─── Видео / стриминг ──────────────────────────────────────────
EOF

if [ "$YT_ACCESS" = "ДА" ]; then
    printf "   %-20s: ✅ %s (~%.0f Mbps)\n" "YouTube (1 поток)" "$YT_SINGLE_STR" "$(awk "BEGIN{print $YT_SINGLE_MBS*8}")"
    printf "   %-20s: ✅ ~%.1f MiB/s (~%.0f Mbps)\n" "YouTube (3 потока)" "$YT_PARALLEL_MBS" "$(awk "BEGIN{print $YT_PARALLEL_MBS*8}")"
else
    printf "   %-20s: ❌ НЕДОСТУПЕН\n" "YouTube"
fi

echo "   ─── Остальные сервисы ────────────────────────────────────────"
for r in "${SVC_RESULTS[@]}"; do
    IFS='|' read -r name status ms <<< "$r"
    printf "   %-20s: %s (%s)\n" "$name" "$status" "$ms"
done

cat <<EOF

══════════════════════════════════════════════════════════════════
                   ЧТО ЭТО ЗНАЧИТ (для человека)
══════════════════════════════════════════════════════════════════
EOF

# ─── CPU ───
if awk "BEGIN{exit !($STEAL_AVG < 5 && $STEAL_MAX < 20)}"; then
    echo "✅ CPU: steal низкий (сред. ${STEAL_AVG}%, пик ${STEAL_MAX}%) — оверселлинга не видно."
elif awk "BEGIN{exit !($STEAL_MAX < 30)}"; then
    echo "⚠️  CPU: steal заметен (сред. ${STEAL_AVG}%, пик ${STEAL_MAX}%) — соседи иногда мешают."
else
    echo "❌ CPU: высокий steal (сред. ${STEAL_AVG}%, пик ${STEAL_MAX}%) — вероятно, сервер перепродан."
fi

# ─── Диск ───
if [ -n "$FIO_P99" ] && [ "$FIO_P99" -lt 5000 ] 2>/dev/null; then
    echo "✅ Диск: latency P99 = ${FIO_P99} us — отлично для баз данных и интерактивных задач."
elif [ -n "$FIO_P99" ] && [ "$FIO_P99" -lt 20000 ] 2>/dev/null; then
    echo "⚠️  Диск: latency P99 = ${FIO_P99} us — приемлемо, но базы данных будут чуть задумчивы."
elif [ -n "$FIO_P99" ]; then
    echo "❌ Диск: latency P99 = ${FIO_P99} us — базы данных будут тормозить."
fi

# ─── IP ───
if [ "$IP_TYPE_RAW" = "hosting" ]; then
    echo "ℹ️  IP: дата-центровый — типично для VPS, но часть сервисов (Netflix, ChatGPT) может ограничивать."
else
    echo "✅ IP: не помечен как hosting — больше доверия от сервисов."
fi

# ─── Сеть ───
NET_OK=0
for r in "${IPERF_RESULTS[@]}"; do
    IFS='|' read -r label send recv ping <<< "$r"
    [ "$send" != "timeout" ] && NET_OK=$((NET_OK+1))
done
echo "🌐 Сеть: успешно проверено $NET_OK из ${#IPERF_RESULTS[@]} локаций."

# ─── YouTube ───
if [ "$YT_ACCESS" = "ДА" ]; then
    if awk "BEGIN{exit !($YT_SINGLE_MBS >= 5)}"; then
        echo "✅ YouTube: 1 поток ~$(awk "BEGIN{printf \"%.0f\", $YT_SINGLE_MBS*8}") Mbps — 4K-стриминг и скачивание без проблем."
    else
        echo "⚠️  YouTube: 1 поток медленный — возможен троттлинг или холодный кэш."
    fi
    if awk "BEGIN{exit !($YT_PARALLEL_MBS >= 10)}"; then
        echo "✅ YouTube: 3 потока ~$(awk "BEGIN{printf \"%.0f\", $YT_PARALLEL_MBS*8}") Mbps — канал широкий, параллельность работает."
    fi
fi

# ─── Сервисы ───
AVAILABLE=0; LIMITED=0; BLOCKED=0
for r in "${SVC_RESULTS[@]}"; do
    IFS='|' read -r name status ms <<< "$r"
    case "$status" in
        ✅*) AVAILABLE=$((AVAILABLE+1));;
        ⚠️*) LIMITED=$((LIMITED+1));;
        ❌*) BLOCKED=$((BLOCKED+1));;
    esac
done
echo "📊 Сервисы: ✅ доступно $AVAILABLE | ⚠️ ограничено $LIMITED | ❌ заблокировано $BLOCKED"

echo ""
echo "📝 Полный лог: $LOG"
echo ""
