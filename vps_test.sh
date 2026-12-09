#!/usr/bin/env bash
# Скрипт проверки VPS: показывает прогресс, даёт выбрать тесты и собирает отчёт.
# Запускать нужно от root: скрипт ставит пакеты и пишет лог в /root.

# Отключаем управление заданиями и прячем служебные ошибки в консоли.
set +m
exec 2>/dev/null

# Все результаты дополнительно пишем в лог с датой и временем.
LOG="/root/vps_test_$(date +%Y%m%d_%H%M%S).log"
: > "$LOG"
# Маленькая функция: добавить строку в лог.
log() { echo "$*" >> "$LOG"; }

# При Ctrl+C или завершении аккуратно убиваем дочерние процессы и чистим временные файлы.
trap 'echo -e "\n\n❌ Прервано."; kill $(jobs -p) 2>/dev/null; rm -f /tmp/vps_* /tmp/ytpar_*.log; exit 1' INT TERM

# Набор символов для крутящегося индикатора прогресса.
SPINNER=('⠋' '⠙' '⠹' '⠸' '⠼' '⠴' '⠦' '⠧' '⠇' '⠏')
SPIN_IDX=0
ELAPSED=0
GLOBAL_PCT=0
STEP_PCT=0

# ── Этап 0: проверка прав и необходимых программ ───────────────────
echo "══════════════════════════════════════════════════════════════════"
echo "                    ТЕСТ VPS: ПОДГОТОВКА"
echo "══════════════════════════════════════════════════════════════════"
echo "Лог-файл: $LOG"
echo ""

# Проверяем, запущен ли скрипт от root.
if [ "$EUID" -ne 0 ]; then
  echo "❌ Ошибка: запускать нужно от имени root (sudo su -)"
  exit 1
fi

# Смотрим, каких утилит не хватает: yt-dlp, iperf3, fio.
INSTALL_YT=0; INSTALL_NET=0; INSTALL_FIO=0
command -v yt-dlp >/dev/null 2>&1 || INSTALL_YT=1
command -v iperf3 >/dev/null 2>&1 || INSTALL_NET=1
command -v fio >/dev/null 2>&1 || INSTALL_FIO=1

# Если чего-то нет — спрашиваем разрешение на установку.
if [ $((INSTALL_YT + INSTALL_NET + INSTALL_FIO)) -gt 0 ]; then
    echo "⚠️  Для теста не хватает некоторых программ:"
    [ $INSTALL_YT -eq 1 ] && echo "   - yt-dlp (для YouTube)"
    [ $INSTALL_NET -eq 1 ] && echo "   - iperf3 (для сети)"
    [ $INSTALL_FIO -eq 1 ] && echo "   - fio (для теста диска)"
    echo ""
    echo -n "Установить их сейчас? (y/n): "
    read choice
    if [[ "$choice" =~ ^[Yy]$ ]]; then
        echo ">>> Установка..."
        # Ждём, пока apt освободится, чтобы установка не упала.
        if fuser /var/lib/dpkg/lock-frontend >/dev/null 2>&1; then
            echo "Ожидание освобождения базы apt (максимум 60 сек)..."
            for _ in {1..60}; do
                fuser /var/lib/dpkg/lock-frontend >/dev/null 2>&1 || break
                sleep 1
            done
        fi
        
        apt-get update -qq >> "$LOG" 2>&1
        # Скачиваем yt-dlp отдельным бинарником.
        if [ $INSTALL_YT -eq 1 ]; then
            curl -sL https://github.com/yt-dlp/yt-dlp/releases/latest/download/yt-dlp -o /usr/local/bin/yt-dlp >> "$LOG" 2>&1
            chmod a+rx /usr/local/bin/yt-dlp
        fi
        # Ставим iperf3 и fio через apt, если они нужны.
        PKGS=""
        [ $INSTALL_NET -eq 1 ] && PKGS="$PKGS iperf3"
        [ $INSTALL_FIO -eq 1 ] && PKGS="$PKGS fio"
        if [ -n "$PKGS" ]; then
            DEBIAN_FRONTEND=noninteractive apt-get install -y -qq -o Dpkg::Options::="--force-confdef" -o Dpkg::Options::="--force-confold" $PKGS >> "$LOG" 2>&1
        fi
        echo "✅ Установка завершена."
    else
        # Если пользователь отказался — помечаем соответствующие тесты как пропущенные.
        echo "⚠️  Пропускаем. Тесты без софта будут отмечены как 'пропущено'."
        [ $INSTALL_YT -eq 1 ] && INSTALL_YT=0
        [ $INSTALL_NET -eq 1 ] && INSTALL_NET=0
        [ $INSTALL_FIO -eq 1 ] && INSTALL_FIO=0
    fi
else
    # Если всё уже установлено — просто сообщаем об этом.
    echo "✅ Все необходимые программы уже установлены."
fi
sleep 1

# ── Этап 0.5: выбор тестов ─────────────────────────────────────────
echo ""
echo "─── ВЫБОР ТЕСТОВ ────────────────────────────────────────────────"
# По умолчанию включены все тесты; ответ "n" отключает конкретный.
RUN_HW=1; RUN_IP=1; RUN_NET=1; RUN_YT=1; RUN_SVC=1

# Спрашиваем по каждому блоку отдельно.
echo -n "Выполнить тест Железа (CPU, диск, система)? (y/n): "
read a; [[ "$a" =~ ^[Nn]$ ]] && RUN_HW=0

echo -n "Выполнить тест IP-информации? (y/n): "
read a; [[ "$a" =~ ^[Nn]$ ]] && RUN_IP=0

echo -n "Выполнить тест Сети (iperf3)? (y/n): "
read a; [[ "$a" =~ ^[Nn]$ ]] && RUN_NET=0

echo -n "Выполнить тест YouTube? (y/n): "
read a; [[ "$a" =~ ^[Nn]$ ]] && RUN_YT=0

echo -n "Выполнить тест Остальных сервисов? (y/n): "
read a; [[ "$a" =~ ^[Nn]$ ]] && RUN_SVC=0

# ── Этап 1: тестирование ───────────────────────────────────────────
TOTAL_STEPS=5
STEP=0
# Эти переменные нужны функции прогресса: текущий шаг, его название и вес.
STEP_NAME=""
STEP_BASE=0
STEP_WEIGHT=0

# Функция рисует одну строку прогресса с общим процентом и процентом шага.
update_ui() {
    local spin="${SPINNER[$SPIN_IDX]}"
    printf "\r\033[K[Общий: %3d%%] [%d/%d] %s... ${spin} %3d%% (%ds)" \
        "$GLOBAL_PCT" "$STEP" "$TOTAL_STEPS" "$STEP_NAME" "$STEP_PCT" "$ELAPSED"
}

# Запускает команду в фоне и обновляет прогресс, пока она работает.
run_step() {
    local est_time=$1
    local pct_start=$2
    local pct_end=$3
    local cmd="$4"
    
    # Запускаем переданную команду в фоне и запоминаем PID.
    local start_t=$SECONDS
    eval "$cmd" >> "$LOG" 2>&1 &
    local pid=$!
    
    # Пока процесс жив — считаем прошедшее время и обновляем проценты.
    while kill -0 "$pid" 2>/dev/null; do
        ELAPSED=$(( SECONDS - start_t ))
        local current_pct=$(( pct_start + (ELAPSED * (pct_end - pct_start) / est_time) ))
        # Не даём проценту шага перескочить выше заданного предела.
        if [ "$current_pct" -gt "$pct_end" ]; then current_pct=$pct_end; fi
        STEP_PCT=$current_pct
        
        GLOBAL_PCT=$(awk "BEGIN{printf \"%d\", $STEP_BASE + ($STEP_PCT * $STEP_WEIGHT / 100)}")
        
        update_ui
        SPIN_IDX=$(( (SPIN_IDX + 1) % 10 ))
        sleep 0.1
    done
    # Ждём завершения команды.
    wait "$pid" 2>/dev/null
}

echo -e "\nНачинаем тесты..."

# ── Шаг 1: железо ──────────────────────────────────────────────────
if [ "$RUN_HW" -eq 1 ]; then
    STEP=1; STEP_NAME="Железо (CPU steal, диск latency)"; STEP_BASE=0; STEP_WEIGHT=25; STEP_PCT=0; ELAPSED=0
    
    # 60 секунд снимаем vmstat, чтобы оценить steal time (насколько CPU "крадут" соседи).
    run_step 60 0 85 "vmstat 1 60 > /tmp/vps_steal.txt"
    # Достаём средний и максимальный steal из вывода vmstat.
    STEAL_AVG=$(awk 'NR>2 && NF>=17 {sum+=$17; n++} END{if(n>0) printf "%.1f", sum/n; else print "0"}' /tmp/vps_steal.txt)
    STEAL_MAX=$(awk 'NR>2 && NF>=17 {if($17>m) m=$17} END{printf "%.0f", m+0}' /tmp/vps_steal.txt)
    
    # Если есть fio, проверяем задержку случайного чтения 4K.
    if command -v fio >/dev/null 2>&1; then
        run_step 10 85 100 "fio --name=lat --ioengine=libaio --rw=randread --bs=4k --size=256M --numjobs=1 --iodepth=1 --runtime=10 --time_based --direct=1 > /tmp/vps_fio.txt"
        FIO_P99=$(grep "99.00th=" /tmp/vps_fio.txt | tail -1 | grep -oE '99\.00th=\[[[:space:]]*[0-9]+\]' | grep -oE '[0-9]+' | head -1)
    fi
else
    # Тест пропущен — просто добавляем его вес к общему прогрессу.
    STEP=$((STEP+1)); GLOBAL_PCT=$((GLOBAL_PCT+25))
fi

# ── Шаг 2: IP-информация ───────────────────────────────────────────
if [ "$RUN_IP" -eq 1 ]; then
    STEP=3; STEP_NAME="IP-информация"; STEP_BASE=50; STEP_WEIGHT=5; STEP_PCT=0; ELAPSED=0
    
    # Сначала узнаём свой внешний IP.
    MYIP=$(timeout 5 curl -s https://ifconfig.me 2>/dev/null)
    # Затем спрашиваем у ipapi.is сведения об IP.
    run_step 5 0 100 "curl -s 'https://api.ipapi.is/?q=${MYIP}' > /tmp/vps_ip.txt"
    IPINFO=$(cat /tmp/vps_ip.txt)
    
    # Выдёргиваем из JSON страну, город, ASN, организацию и тип IP.
    IP_COUNTRY=$(echo "$IPINFO" | grep -oE '"country":"[^"]*"' | head -1 | cut -d'"' -f4)
    IP_CITY=$(echo "$IPINFO" | grep -oE '"city":"[^"]*"' | head -1 | cut -d'"' -f4)
    IP_ASN=$(echo "$IPINFO" | grep -oE '"asn":[0-9]+' | head -1 | cut -d: -f2)
    IP_ORG=$(echo "$IPINFO" | grep -oE '"org":"[^"]*"' | head -1 | cut -d'"' -f4)
    IP_TYPE_RAW=$(echo "$IPINFO" | grep -oE '"type":"[^"]*"' | head -1 | cut -d'"' -f4)
    # Переводим технический тип IP в понятный человеку текст.
    case "$IP_TYPE_RAW" in
        hosting) IP_TYPE="Дата-центр (IDC)";;
        isp)     IP_TYPE="Резидентный (ISP)";;
        *)       IP_TYPE="${IP_TYPE_RAW:-неизвестен}";;
    esac
else
    # Тест IP пропущен — добавляем его вес к прогрессу.
    STEP=$((STEP+1)); GLOBAL_PCT=$((GLOBAL_PCT+5))
fi

# ── Шаг 3: сеть через iperf3 ───────────────────────────────────────
STEP=4; STEP_NAME="Сеть (iperf3)"; STEP_BASE=55; STEP_WEIGHT=30; STEP_PCT=0; ELAPSED=0

# Список серверов: подпись|хост|порт.
IPERF_SERVERS=(
    "Москва, RU|speedtest.hostkey.ru|5201"
    "Хельсинки, FI|spd-fisrv.hostkey.com|5201"
    "Таллинн, EE|138.124.100.47|5201"
    "Амстердам, NL|speedtest.nl3.mirhosting.net|5201"
    "Франкфурт, DE|fra.speedtest.clouvider.net|5200"
)
# Здесь будем хранить результаты по каждому серверу.
IPERF_RESULTS=()
N=${#IPERF_SERVERS[@]}

# Если iperf3 доступен и тест сети включён — проходим по серверам.
if [ "$RUN_NET" -eq 1 ] && command -v iperf3 >/dev/null 2>&1; then
    for i in "${!IPERF_SERVERS[@]}"; do
        # Делим 100% шага на все серверы, чтобы прогресс шёл ровно.
        pct_start=$(( i * 100 / N ))
        pct_end=$(( (i+1) * 100 / N ))
        # Разбираем строку сервера на подпись, хост и порт.
        IFS='|' read -r label host port <<< "${IPERF_SERVERS[$i]}"
        
        # Проверяем скорость от нас, к нам и пинг. timeout не даёт зависнуть.
        run_step 10 $pct_start $pct_end "bash -c \"
            timeout 15 iperf3 -c '$host' -p '$port' -t 5 -P 4 -f m > /tmp/vps_iperf_send 2>&1
            timeout 15 iperf3 -c '$host' -p '$port' -t 5 -P 4 -R -f m > /tmp/vps_iperf_recv 2>&1
            ping -c 3 -W 2 '$host' > /tmp/vps_iperf_ping 2>&1
        \""
        
        # Вытаскиваем числа скорости и пинга из вывода iperf3/ping.
        SEND=$(grep "sender" /tmp/vps_iperf_send 2>/dev/null | tail -1 | grep -oE '[0-9.]+ [MGK]?bits/sec' | head -1)
        RECV=$(grep "sender" /tmp/vps_iperf_recv 2>/dev/null | tail -1 | grep -oE '[0-9.]+ [MGK]?bits/sec' | head -1)
        PING=$(grep -oE 'time=[0-9.]+ ms' /tmp/vps_iperf_ping 2>/dev/null | tail -1 | cut -d= -f2)
        
        # Сохраняем сырой вывод в общий лог.
        cat /tmp/vps_iperf_send /tmp/vps_iperf_recv /tmp/vps_iperf_ping >> "$LOG" 2>/dev/null
        
        # Если отправка не получилась — считаем сервер недоступным.
        if [ -z "$SEND" ]; then
            IPERF_RESULTS+=("$label|timeout|-|-|-")
        else
            IPERF_RESULTS+=("$label|${SEND}|${RECV:-n/a}|${PING:-n/a}")
        fi
    done
else
    # Тест сети пропущен — добавляем его вес к прогрессу.
    GLOBAL_PCT=$((GLOBAL_PCT+30))
fi

# ── Шаг 4: YouTube ─────────────────────────────────────────────────
if [ "$RUN_YT" -eq 1 ] && command -v yt-dlp >/dev/null 2>&1; then
    STEP=2; STEP_NAME="YouTube (1 и 3 потока)"; STEP_BASE=25; STEP_WEIGHT=25; STEP_PCT=0; ELAPSED=0
    
    # Тестовое видео и формат 137 (обычно 1080p без звука).
    YT_URL="https://www.youtube.com/watch?v=dQw4w9WgXcQ"
    YT_FMT="137"
    # Флаги доступа и скорости по умолчанию.
    YT_ACCESS="НЕТ"; YT_SINGLE_MBS=0; YT_PARALLEL_MBS=0; YT_SINGLE_STR="n/a"
    
    # Сначала проверяем, доступен ли YouTube для yt-dlp.
    if yt-dlp --simulate --no-warnings "$YT_URL" >> "$LOG" 2>&1; then
        YT_ACCESS="ДА"
        
        # Один поток: качаем в /dev/null и смотрим скорость.
        run_step 30 0 50 "yt-dlp -f $YT_FMT --no-part -o /dev/null $YT_URL"
        YT_SINGLE_STR=$(grep -oE 'at [0-9.]+ ?[KMG]iB/s' "$LOG" | tail -1 | sed 's/^at *//')
        [ -z "$YT_SINGLE_STR" ] && YT_SINGLE_STR="n/a"
        # Преобразуем строку скорости в MiB/s для отчёта.
        if echo "$YT_SINGLE_STR" | grep -qE '[KMG]iB/s'; then
            v=$(echo "$YT_SINGLE_STR" | grep -oE '[0-9.]+' | head -1)
            u=$(echo "$YT_SINGLE_STR" | grep -oE '[KMG]iB/s' | head -1)
            case "$u" in
                GiB/s) YT_SINGLE_MBS=$(awk "BEGIN{print $v*1024}") ;;
                MiB/s) YT_SINGLE_MBS=$v ;;
                KiB/s) YT_SINGLE_MBS=$(awk "BEGIN{print $v/1024}") ;;
            esac
        fi
        
        # Три параллельных потока: так видно, умеет ли канал держать нагрузку.
        run_step 30 50 100 "bash -c \"
            ( timeout 300 yt-dlp -f '$YT_FMT' --no-part -o /dev/null '$YT_URL' > /tmp/ytpar_1.log 2>&1 ) &
            ( timeout 300 yt-dlp -f '$YT_FMT' --no-part -o /dev/null '$YT_URL' > /tmp/ytpar_2.log 2>&1 ) &
            ( timeout 300 yt-dlp -f '$YT_FMT' --no-part -o /dev/null '$YT_URL' > /tmp/ytpar_3.log 2>&1 ) &
            wait
        \""
        # Собираем скорости из трёх логов и суммируем.
        for j in 1 2 3; do
            cat "/tmp/ytpar_$j.log" >> "$LOG"
            grep -oE 'at [0-9.]+ ?[KMG]iB/s' "/tmp/ytpar_$j.log" | tail -1 | sed 's/^at *//' >> /tmp/vps_par_tmp
            rm -f "/tmp/ytpar_$j.log"
        done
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
        done < /tmp/vps_par_tmp
    fi
else
    # YouTube пропущен — добавляем вес шага к прогрессу.
    GLOBAL_PCT=$((GLOBAL_PCT+25))
fi

# ── Шаг 5: доступ к сервисам ───────────────────────────────────────
if [ "$RUN_SVC" -eq 1 ]; then
    STEP=5; STEP_NAME="Доступ к сервисам"; STEP_BASE=85; STEP_WEIGHT=15; STEP_PCT=0; ELAPSED=0
    
    # Список сервисов: имя|URL.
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
    # Сюда складываем результаты проверки.
    SVC_RESULTS=()
    NSVC=${#SERVICES[@]}
    
    # Проходим по сервисам и делим прогресс шага на их количество.
    for i in "${!SERVICES[@]}"; do
        pct_start=$(( i * 100 / NSVC ))
        pct_end=$(( (i+1) * 100 / NSVC ))
        IFS='|' read -r name url <<< "${SERVICES[$i]}"
        
        # curl проверяет HTTP-код и время ответа, не скачивая страницу целиком.
        run_step 3 $pct_start $pct_end "curl -sL --max-time 8 -o /dev/null -w '%{http_code}|%{time_total}' '$url' > /tmp/vps_svc_result"
        
        # Разбираем ответ curl: код и время.
        result=$(tr -d '[:space:]' < /tmp/vps_svc_result)
        code=$(echo "$result" | cut -d'|' -f1)
        time_s=$(echo "$result" | cut -d'|' -f2)
        [ -z "$code" ] && code="000"
        [ -z "$time_s" ] && time_s="0"
        ms=$(awk "BEGIN{printf \"%d\", $time_s * 1000}")
        
        # Превращаем HTTP-код в понятный статус.
        case "$code" in
            200|301|302|307|308) status="✅ Доступен";;
            401|403|451)         status="⚠️ Ограничен ($code)";;
            000)                 status="❌ Заблокирован";;
            *)                   status="⚠️ Код $code";;
        esac
        SVC_RESULTS+=("$name|$status|${ms} ms")
    done
else
    # Тест сервисов пропущен — добавляем его вес к прогрессу.
    GLOBAL_PCT=$((GLOBAL_PCT+15))
fi

# Принудительно доводим прогресс до 100% и переводим строку.
GLOBAL_PCT=100
STEP_PCT=100
update_ui
printf "\n"

# ── Сбор системной информации для отчёта ───────────────────────────
CPU_MODEL=$(lscpu | awk -F: '/Model name/ {gsub(/^[ \t]+|[ \t]+$/,"",$2); print $2; exit}')
CPU_CORES=$(nproc)
CPU_MHZ=$(lscpu | awk -F: '/CPU MHz/ {gsub(/^[ \t]+|[ \t]+$/,"",$2); print $2; exit}')
# Проверяем AES-NI и виртуализацию по флагам CPU.
AES_STATUS="❌ Отключён"
lscpu | grep -i '^Flags' | grep -qi aes && AES_STATUS="✅ Включён"
VMX_STATUS="❌ Отключён"
VMX_FLAG=$(lscpu | grep -i '^Flags' | grep -oE 'vmx|svm' | head -1)
[ -n "$VMX_FLAG" ] && VMX_STATUS="✅ Включён ($VMX_FLAG)"
# Собираем память, диск, ОС и ядро.
HYPERVISOR=$(lscpu | awk -F: '/Hypervisor vendor/ {gsub(/^[ \t]+|[ \t]+$/,"",$2); print $2; exit}')
RAM_TOTAL=$(free -h | awk '/^Mem:/ {print $2}')
RAM_AVAIL=$(free -h | awk '/^Mem:/ {print $7}')
SWAP_TOTAL=$(free -h | awk '/^Swap:/ {print $2}')
DISK_TOTAL=$(df -h / | awk 'NR==2 {print $2}')
DISK_FREE=$(df -h / | awk 'NR==2 {print $4}')
OS_NAME=$(grep PRETTY_NAME /etc/os-release 2>/dev/null | cut -d= -f2 | tr -d '"')
KERNEL=$(uname -r)

# ── Этап 2: очистка и итоговый отчёт ───────────────────────────────
echo -e "\nУборка временных файлов..."
# Удаляем временные файлы тестов.
rm -f /tmp/vps_* /tmp/ytpar_*.log 2>/dev/null

# Спрашиваем, удалять ли установленные для теста программы.
# Проверяем именно наличие команд в системе, а не флаги установки.
if command -v yt-dlp >/dev/null 2>&1 || command -v iperf3 >/dev/null 2>&1 || command -v fio >/dev/null 2>&1; then
    echo -n "Удалить использованные для теста программы (yt-dlp, iperf3, fio)? (y/n): "
    read cleanup
    if [[ "$cleanup" =~ ^[Yy]$ ]]; then
        echo ">>> Удаление..."
        # Удаляем только те пакеты, которые реально есть.
        PKGS_REMOVE=""
        command -v iperf3 >/dev/null 2>&1 && PKGS_REMOVE="$PKGS_REMOVE iperf3"
        command -v fio >/dev/null 2>&1 && PKGS_REMOVE="$PKGS_REMOVE fio"
        
        if [ -n "$PKGS_REMOVE" ]; then
            DEBIAN_FRONTEND=noninteractive apt-get remove -y -qq $PKGS_REMOVE >> "$LOG" 2>&1
        fi
        # yt-dlp ставился файлом, поэтому удаляем его вручную.
        if [ -f /usr/local/bin/yt-dlp ]; then
            rm -f /usr/local/bin/yt-dlp
        fi
    fi
fi

sleep 1
# Очищаем экран, чтобы отчёт был перед глазами.
clear

echo "══════════════════════════════════════════════════════════════════"
echo "                    ИТОГОВЫЙ ОТЧЁТ О VPS"
echo "══════════════════════════════════════════════════════════════════"
# Печатаем отчёт блоками через cat <<EOF.
cat <<EOF

🖥  ЖЕЛЕЗО
   ─── Процессор ────────────────────────────────────────────────
   Модель     : $CPU_MODEL
   Ядер       : $CPU_CORES
   Частота    : ${CPU_MHZ:-n/a} MHz
   AES-NI     : $AES_STATUS
   VM-x/AMD-V : $VMX_STATUS
   Steal (60с): средний ${STEAL_AVG:-n/a}% | пиковый ${STEAL_MAX:-n/a}%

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

# Блок сети: если результатов нет — пишем, что тест пропущен.
if [ ${#IPERF_RESULTS[@]} -eq 0 ]; then
    echo "   (тест сети был пропущен)"
else
    for r in "${IPERF_RESULTS[@]}"; do
        IFS='|' read -r label send recv ping <<< "$r"
        if [ "$send" = "timeout" ]; then
            printf "   • %-22s : ❌ timeout\n" "$label"
        else
            printf "   • %-22s : ↓ %-15s ↑ %-15s ping %s\n" "$label" "$send" "$recv" "$ping"
        fi
    done
fi

cat <<EOF

🎬  ДОСТУП К СЕРВИСАМ
   ─── Видео / стриминг ──────────────────────────────────────────
EOF
# Блок YouTube: показываем скорость одного и трёх потоков.
if [ "$YT_ACCESS" = "ДА" ]; then
    printf "   %-20s: ✅ %s (~%.0f Mbps)\n" "YouTube (1 поток)" "$YT_SINGLE_STR" "$(awk "BEGIN{print $YT_SINGLE_MBS*8}")"
    printf "   %-20s: ✅ ~%.1f MiB/s (~%.0f Mbps)\n" "YouTube (3 потока)" "$YT_PARALLEL_MBS" "$(awk "BEGIN{print $YT_PARALLEL_MBS*8}")"
else
    printf "   %-20s: ❌ НЕДОСТУПЕН / ПРОПУЩЕН\n" "YouTube"
fi
echo "   ─── Остальные сервисы ────────────────────────────────────────"
# Блок остальных сервисов: если тест пропущен — так и пишем.
if [ ${#SVC_RESULTS[@]} -eq 0 ]; then
    echo "   (тест сервисов пропущен)"
else
    for r in "${SVC_RESULTS[@]}"; do
        IFS='|' read -r name status ms <<< "$r"
        printf "   %-20s: %s (%s)\n" "$name" "$status" "$ms"
    done
fi

cat <<EOF

══════════════════════════════════════════════════════════════════
                   ЧТО ЭТО ЗНАЧИТ (для человека)
══════════════════════════════════════════════════════════════════
EOF

# Простые выводы по steal time: низкий, заметный или высокий.
if awk "BEGIN{exit !(${STEAL_AVG:-0} < 5 && ${STEAL_MAX:-0} < 20)}"; then
    echo "✅ CPU: steal низкий (сред. ${STEAL_AVG}%, пик ${STEAL_MAX}%) — оверселлинга не видно."
elif awk "BEGIN{exit !(${STEAL_MAX:-0} < 30)}"; then
    echo "⚠️  CPU: steal заметен (сред. ${STEAL_AVG}%, пик ${STEAL_MAX}%) — соседи иногда мешают."
else
    echo "❌ CPU: высокий steal (сред. ${STEAL_AVG}%, пик ${STEAL_MAX}%) — вероятно, сервер перепродан."
fi

# Оценка задержки диска по P99.
if [ -n "${FIO_P99:-}" ] && [ "$FIO_P99" -lt 5000 ] 2>/dev/null; then
    echo "✅ Диск: latency P99 = ${FIO_P99} us — отлично для БД и интерактивных задач."
elif [ -n "${FIO_P99:-}" ] && [ "$FIO_P99" -lt 20000 ] 2>/dev/null; then
    echo "⚠️  Диск: latency P99 = ${FIO_P99} us — приемлемо, БД будут чуть задумчивы."
elif [ -n "${FIO_P99:-}" ]; then
    echo "❌ Диск: latency P99 = ${FIO_P99} us — БД будут тормозить."
fi

# Поясняем, что значит тип IP для доверия сервисов.
if [ "${IP_TYPE_RAW:-}" = "hosting" ]; then
    echo "ℹ️  IP: дата-центровый — типично для VPS, часть сервисов может ограничивать."
else
    echo "✅ IP: не помечен как hosting — больше доверия от сервисов."
fi

# Считаем, сколько серверов iperf3 ответило успешно.
if [ ${#IPERF_RESULTS[@]} -gt 0 ]; then
    NET_OK=0
    for r in "${IPERF_RESULTS[@]}"; do
        IFS='|' read -r label send recv ping <<< "$r"
        [ "$send" != "timeout" ] && NET_OK=$((NET_OK+1))
    done
    echo "🌐 Сеть: успешно проверено $NET_OK из ${#IPERF_RESULTS[@]} локаций."
fi

# Оценка YouTube: хватает ли скорости для 4K и параллельных потоков.
if [ "$YT_ACCESS" = "ДА" ]; then
    if awk "BEGIN{exit !($YT_SINGLE_MBS >= 5)}"; then
        echo "✅ YouTube: 1 поток ~$(awk "BEGIN{printf \"%.0f\", $YT_SINGLE_MBS*8}") Mbps — 4K-стриминг без проблем."
    else
        echo "⚠️  YouTube: 1 поток медленный — возможен троттлинг или холодный кэш."
    fi
    if awk "BEGIN{exit !($YT_PARALLEL_MBS >= 10)}"; then
        echo "✅ YouTube: 3 потока ~$(awk "BEGIN{printf \"%.0f\", $YT_PARALLEL_MBS*8}") Mbps — канал широкий, параллельность работает."
    fi
fi

# Итог по сервисам: доступны, ограничены, заблокированы.
if [ ${#SVC_RESULTS[@]} -gt 0 ]; then
    AVAILABLE=0; LIMITED=0; BLOCKED=0
    for r in "${SVC_RESULTS[@]}"; do
        IFS='|' read -r name status ms <<< "$r"
        case "$status" in
            ✅*) AVAILABLE=$((AVAILABLE+1));;
            ⚠️*) LIMITED=$((LIMITED+1));;
            ❌*) BLOCKED=$((BLOCKED+1));;
        esac
    done
    echo "📊 Сервисы: ✅ $AVAILABLE | ⚠️ $LIMITED | ❌ $BLOCKED"
fi

echo ""
echo "📝 Полный лог: $LOG"
echo "══════════════════════════════════════════════════════════════════"
