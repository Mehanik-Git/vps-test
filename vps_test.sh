#!/usr/bin/env bash
# VPS + YouTube test. Тихий режим. Итоговый отчёт для человека.
# Запуск: bash vps_test.sh    (или chmod +x && ./vps_test.sh)

LOG="/root/vps_test_$(date +%Y%m%d_%H%M%S).log"
: > "$LOG"
log() { echo "$*" >> "$LOG"; }

echo "Тестирование VPS запущено. Лог: $LOG"
echo "Полный отчёт в конце (2–4 минуты)."
echo ""

# ═════════ 1/4. yt-dlp ═════════
printf "[1/4] Проверка yt-dlp... "
if ! command -v yt-dlp >/dev/null 2>&1; then
    log "Устанавливаю yt-dlp..."
    curl -sL https://github.com/yt-dlp/yt-dlp/releases/latest/download/yt-dlp \
        -o /usr/local/bin/yt-dlp >> "$LOG" 2>&1
    chmod a+rx /usr/local/bin/yt-dlp
fi
echo "OK"

# ═════════ 2/4. YouTube: 1 поток ═════════
YT_URL="https://www.youtube.com/watch?v=dQw4w9WgXcQ"
YT_FMT="137"           # 1080p video-only, ~77 MiB
YT_ACCESS="НЕТ"
YT_SINGLE_MBS=0
YT_PARALLEL_MBS=0
YT_SINGLE_STR="n/a"

printf "[2/4] YouTube, 1 поток... "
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
    echo "OK — $YT_SINGLE_STR"
else
    echo "НЕДОСТУПЕН"
fi

# ═════════ 3/4. YouTube: 3 параллельных потока ═════════
printf "[3/4] YouTube, 3 потока... "
if [ "$YT_ACCESS" = "ДА" ]; then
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
    printf "OK — %.1f MiB/s суммарно\n" "$YT_PARALLEL_MBS"
else
    echo "пропущено"
fi

# ═════════ 4/4. YABS (сеть + диск, без Geekbench) ═════════
printf "[4/4] YABS (сеть + диск)... "
YABS_TMP=$(mktemp)
curl -sL yabs.sh 2>/dev/null | timeout 600 bash -s -- >> "$YABS_TMP" 2>&1
sed -i 's/\x1b\[[0-9;]*m//g' "$YABS_TMP"
cat "$YABS_TMP" >> "$LOG"

NET_SEND=$(grep -A2 "Provider.*Location.*Send Speed" "$YABS_TMP" | tail -1 \
           | grep -oE '[0-9.]+ [MG]bits/sec' | sed -n '1p')
NET_RECV=$(grep -A2 "Provider.*Location.*Send Speed" "$YABS_TMP" | tail -1 \
           | grep -oE '[0-9.]+ [MG]bits/sec' | sed -n '2p')
FIO_LINE=$(grep -A10 "fio Disk Speed" "$YABS_TMP" | grep "Total" | head -1)
FIO_4K=$(echo "$FIO_LINE" | grep -oE '[0-9.]+ [MG]B/s' | sed -n '1p')
FIO_64K=$(echo "$FIO_LINE" | grep -oE '[0-9.]+ [MG]B/s' | sed -n '2p')

rm -f "$YABS_TMP"
echo "OK"
echo ""

# ═════════ Системная информация в лог ═════════
{
    echo "=== CPU ==="; lscpu
    echo; echo "=== RAM ==="; free -h
    echo; echo "=== DISKS ==="; lsblk -d -o NAME,MODEL,ROTA,TRAN,SIZE
} >> "$LOG" 2>&1

CPU_MODEL=$(lscpu | awk -F: '/Model name/ {gsub(/^[ \t]+|[ \t]+$/,"",$2); print $2; exit}')
CPU_CORES=$(nproc)
HYPERVISOR=$(lscpu | awk -F: '/Hypervisor vendor/ {gsub(/^[ \t]+|[ \t]+$/,"",$2); print $2; exit}')
RAM_TOTAL=$(free -h | awk '/^Mem:/ {print $2}')
RAM_AVAIL=$(free -h | awk '/^Mem:/ {print $7}')
DISK_TOTAL=$(df -h / | awk 'NR==2 {print $2}')
DISK_FREE=$(df -h / | awk 'NR==2 {print $4}')
OS_NAME=$(grep PRETTY_NAME /etc/os-release 2>/dev/null | cut -d= -f2 | tr -d '"')
KERNEL=$(uname -r)

# ═════════ Итоговый отчёт ═════════
cat <<EOF

══════════════════════════════════════════════════════════════════
                    ИТОГОВЫЙ ОТЧЁТ О VPS
══════════════════════════════════════════════════════════════════

🖥  ЖЕЛЕЗО
   Процессор : $CPU_MODEL
   Ядер     : $CPU_CORES
   Виртуал.  : ${HYPERVISOR:-bare metal / не определяется}
   RAM       : $RAM_TOTAL (доступно $RAM_AVAIL)
   Диск      : $DISK_TOTAL (свободно $DISK_FREE)
   ОС        : ${OS_NAME:-неизвестно}, ядро $KERNEL

🌐  СЕТЬ (тест до London)
   Отдача    : ${NET_SEND:-не определено}
   Приём     : ${NET_RECV:-не определено}

💾  ДИСК (fio, суммарно чтение+запись)
   4k блок   : ${FIO_4K:-не определено}
   64k блок  : ${FIO_64K:-не определено}

🎬  YOUTUBE
   Доступ     : $YT_ACCESS
   1 поток    : $YT_SINGLE_STR
   3 потока   : ~$(awk "BEGIN{printf \"%.1f\", $YT_PARALLEL_MBS}") MiB/s суммарно

══════════════════════════════════════════════════════════════════
                   ЧТО ЭТО ЗНАЧИТ
══════════════════════════════════════════════════════════════════
EOF

if [ "$YT_ACCESS" != "ДА" ]; then
    echo "❌ YouTube с этого VPS недоступен."
    echo "   Проверьте сеть или поставьте JS-рантайм (deno) для yt-dlp."
else
    if awk "BEGIN{exit !($YT_SINGLE_MBS >= 5)}"; then
        printf "✅ Одиночная загрузка: %s (~%.0f Мбит/с)\n" \
            "$YT_SINGLE_STR" "$(awk "BEGIN{print $YT_SINGLE_MBS*8}")"
        echo "   Стриминг 4K и скачивание видео — без проблем."
    elif awk "BEGIN{exit !($YT_SINGLE_MBS >= 1)}"; then
        printf "⚠️  Одиночная загрузка: %s (~%.0f Мбит/с)\n" \
            "$YT_SINGLE_STR" "$(awk "BEGIN{print $YT_SINGLE_MBS*8}")"
        echo "   Для 1080p-стриминга хватит, крупные файлы — долго."
    else
        printf "⚠️  Одиночная загрузка очень медленная: %s\n" "$YT_SINGLE_STR"
        echo "   Возможен троттлинг по IP или холодный кэш CDN."
    fi

    if awk "BEGIN{exit !($YT_PARALLEL_MBS >= 10)}"; then
        printf "✅ 3 потока суммарно: ~%.1f MiB/s (~%.0f Мбит/с)\n" \
            "$YT_PARALLEL_MBS" "$(awk "BEGIN{print $YT_PARALLEL_MBS*8}")"
        echo "   Канал широкий. Для массового скачивания запускайте"
        echo "   несколько загрузок сразу — скорость суммируется."
    elif awk "BEGIN{exit !($YT_PARALLEL_MBS >= 1)}"; then
        printf "⚠️  3 потока: ~%.1f MiB/s. Канал узкий, параллельность не помогает.\n" \
            "$YT_PARALLEL_MBS"
    else
        echo "⚠️  Параллельный тест не дал результата."
    fi

    # Сравнение с iperf3
    if [ -n "$NET_SEND" ]; then
        NS=$(echo "$NET_SEND" | grep -oE '[0-9.]+' | head -1)
        case "$NET_SEND" in
            *Gbits*) NS_MBIT=$(awk "BEGIN{print $NS*1000}") ;;
            *Mbits*) NS_MBIT=$NS ;;
            *) NS_MBIT=0 ;;
        esac
        if awk "BEGIN{exit !($NS_MBIT > 0 && $YT_PARALLEL_MBS > 0)}"; then
            PCT=$(awk "BEGIN{printf \"%.0f\", ($YT_PARALLEL_MBS*8 / $NS_MBIT)*100}")
            echo ""
            echo "📊 YouTube использует ~${PCT}% от ширины канала ($NET_SEND)."
            if [ "$PCT" -ge 50 ]; then
                echo "   Канал используется хорошо, троттлинга не видно."
            else
                echo "   При массовом скачивании включайте параллельные загрузки."
            fi
        fi
    fi

    # Детектор «холодного кэша»: 1 поток медленный, 3 — быстрые
    if awk "BEGIN{exit !($YT_SINGLE_MBS < 5 && $YT_PARALLEL_MBS > 10)}"; then
        PER=$(awk "BEGIN{printf \"%.1f\", $YT_PARALLEL_MBS/3}")
        if awk "BEGIN{exit !($PER > $YT_SINGLE_MBS*2)}"; then
            echo ""
            echo "💡 Первый тест был медленнее, потому что попал на холодный"
            echo "   кэш CDN. После прогрева скорость выросла до ~${PER} MiB/s"
            echo "   на поток — это нормальное поведение YouTube, не троттлинг."
        fi
    fi
fi

echo ""
echo "📝 Полный лог: $LOG"
echo ""
