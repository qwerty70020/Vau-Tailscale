#!/system/bin/sh
#
# Vau Tailscale — KernelSU late_start service
# ---------------------------------------------------------------------------
# Запускає tailscaled від root і не дає йому померти. Усе потрібне лежить у
# /data/adb/tailscale — це DE-сховище, доступне ще до першого розблокування
# власником. У цьому весь сенс модуля: і застосунок Tailscale, і Termux живуть
# у CE-сховищі й не можуть стартувати, доки не введено PIN, тож телефон, що
# перезавантажився без нагляду, недосяжний, поки хтось до нього не підійде.
#
# Типовий режим — userspace networking: без інтерфейсу tailscale0, без ip rule,
# без iptables. Тому він не може здалеку покласти мережу телефону й не б'ється
# із застосунком Tailscale за єдиний VPN-слот Android. Режим kernel-TUN існує
# (TUN_MODE=kernel), але його не можна вмикати, доки не закриті знахідки щодо
# DNS і маршрутизації з docs/vau/AUDIT.md.
#
# !!! ТРИМАЙ ЦЕЙ ФАЙЛ ЛИШЕ З LF (без CRLF) І НЕ ПАКУЙ ЙОГО В ZIP НА WINDOWS !!!
# ---------------------------------------------------------------------------

MODDIR=${0%/*}

# ----- налаштування -----------------------------------------------------------
# Тут — типові значення; свої телефон тримає у $CONF, поза каталогом модуля,
# куди не дістає ні оновлення, ні перевстановлення.
STATE=/data/adb/tailscale
CONF=/data/adb/vau-tailscale.conf
LOG=/data/local/tmp/vau_tailscale.log

TUN_MODE=userspace       # userspace = без інтерфейсу/маршрутів/iptables; kernel = повний TUN
EXTRA_ARGS=""            # додаткові прапорці tailscaled, напр. --socks5-server=127.0.0.1:1055
HOTSPOT_SHARE=0          # лише kernel: 1 = роздавати tailnet клієнтам точки доступу (MASQUERADE на tailscale0)
HEALTH_INTERVAL=60       # секунд між перевірками здоров'я
HEALTH_FAILS=3           # стільки провалених перевірок поспіль — і демон перезапускається
HEALTH_STARTING_MAX=10   # стільки перевірок поспіль у NoState/Starting ПРИ мережі — вже зависання
RESTART_MIN=5            # перша затримка перезапуску, секунд
RESTART_MAX=300          # стеля експоненційного відкату, секунд
HEALTHY_AFTER=600        # запуск, що прожив стільки, вважається здоровим і скидає відкат
DAEMON_LOG_MAX_KB=2048   # ротувати лог демона понад цей розмір

# Запуск, коротший за це, — «швидкий провал»: так поводиться бінарник, який
# узагалі не може стартувати, на відміну від того, що працював і потім упав.
FAST_FAIL_SECS=60
# Після стількох швидких провалів поспіль повертається попередній бінарник.
# Інакше оновлення, що ламає демон, лишає телефон недосяжним, а єдиний шлях
# усередину — саме те, що щойно зламалось.
ROLLBACK_FAILS=3

# Необов'язково: адреса в tailnet, яку пінгувати як СПРАВЖНЮ перевірку
# досяжності. Сокет, що відповідає, доводить лише, що демон живий, а не що
# вузол може з кимось говорити: 2026-09-10 порожня політика tailnet лишила цей
# вузол цілком чуйним і цілком відрізаним. Постав сюди peer, який важливий,
# наприклад домашній сервер.
HEALTH_PEER=""
# Необов'язково: push-URL Uptime Kuma, який смикається, поки вузол здоровий.
# Сигнал — тиша: вимкнений телефон не може повідомити, що він вимкнений, тож
# тривогу має здіймати саме відсутність push.
KUMA_PUSH_URL=""
# host:port власного SOCKS-проксі демона, коли push має йти через tailnet,
# а VPN-застосунок його не несе.
KUMA_VIA_SOCKS=""

[ -f "$CONF" ] && . "$CONF"

BIN="$STATE/tailscaled"
PREV="$STATE/tailscaled.prev"
CLI="$STATE/tailscale"
SOCK="$STATE/tailscaled.sock"
DLOG="$STATE/daemon.log"
HIST="$STATE/history.log"
PIDFILE="$STATE/tailscaled.pid"
SUPFILE="$STATE/supervisor.pid"
HLTFILE="$STATE/health.pid"

log() { echo "[$(date '+%m-%d %H:%M:%S')] $*" >> "$LOG"; }

# Історія фіксує ЛИШЕ ПЕРЕХОДИ — піднявся, впав, відкат, перезапуск. Рядок тут
# означає, що щось змінилося; саме це робить «уночі відвалилось» питанням із
# відповіддю, а не спогадом.
hist() { echo "[$(date '+%m-%d %H:%M:%S')] $*" >> "$HIST"; }

# pid-файли переживають перезавантаження, а pid-и — ні: 2026-10-06 після
# ребуту health.pid указував на GNSS HAL, supervisor.pid — на чужий процес,
# і «supervisor уже працює» лишило телефон поза tailnet. Тому живий pid ще
# не наш: перевіряємо, що /proc/$pid/cmdline містить очікуване ім'я.
#
# ⛔ Шаблон мусить бути УНІКАЛЬНИМ, і 10-06 цього не дотягнули. Перевірка стояла
# на підрядку `service.sh`, а такий файл має КОЖЕН модуль Magisk — тож вона ловила
# чужий процес так само охоче, як свій. 2026-11-07 після оновлення на 1.102.5 Норд
# саме так лишився без другої дороги: `supervisor уже працює — нічого робити` о
# 12:31:02 при нулі власних демонів, вузол `nord-root` офлайн. Тому шаблон тепер —
# ПОВНИЙ шлях скрипта (`$MODDIR/service.sh`): він не збігається ні з чиїм іншим.
#
# pid_ours <pidfile> <шаблон> — друкує pid і повертає 0, лише якщо це наш процес.
pid_ours() {
    _pid=$(cat "$1" 2>/dev/null)
    case "$_pid" in ''|*[!0-9]*) return 1 ;; esac
    case "$(tr '\0' ' ' < "/proc/$_pid/cmdline" 2>/dev/null)" in
        *"$2"*) echo "$_pid"; return 0 ;;
    esac
    return 1
}

# ----- допоміжні функції ------------------------------------------------------

tun_flag() {
    case "$TUN_MODE" in
        kernel) echo "tailscale0,userspace-networking" ;;   # спробувати TUN, інакше відкат
        *)      echo "userspace-networking" ;;
    esac
}

rotate_log() {
    f=$1; max=$2
    [ -f "$f" ] || return 0
    sz=$(stat -c %s "$f" 2>/dev/null || echo 0)
    [ "$((sz / 1024))" -ge "$max" ] && mv -f "$f" "$f.1"
    return 0
}

# Демон навмисно отримує ЧИСТЕ оточення. tailscaled передає своє оточення
# сесіям Tailscale SSH і шукає допоміжні бінарники через PATH; PATH,
# успадкований від термінального застосунку, означав би, що root запускає
# бінарники, які може переписати не-root uid (docs/vau/AUDIT.md, H3/H5).
start_daemon() {
    rotate_log "$DLOG" "$DAEMON_LOG_MAX_KB"
    # shellcheck disable=SC2086
    env -i PATH=/system/bin HOME="$STATE" TMPDIR=/data/local/tmp \
        TS_ANDROID_HOTSPOT_SHARE="$([ "$HOTSPOT_SHARE" = 1 ] && echo true || echo false)" \
        "$BIN" \
        --statedir="$STATE" \
        --socket="$SOCK" \
        --tun="$(tun_flag)" \
        --no-logs-no-support \
        $EXTRA_ARGS \
        >> "$DLOG" 2>&1 &
    daemon_pid=$!
    echo "$daemon_pid" > "$PIDFILE"
}

backend_state() {
    "$CLI" --socket="$SOCK" status --json 2>/dev/null \
        | grep -o '"BackendState"[[:space:]]*:[[:space:]]*"[^"]*"' \
        | head -1 | sed 's/.*"\([^"]*\)"$/\1/'
}

# Здоров'я судимо за ВІДПОВІДДЮ, а не за живим pid, і за ПРАВИЛЬНОЮ відповіддю.
# «Сокет відповів» було перевіркою тут, доки порожня політика tailnet не довела
# її марність: status відповідав миттєво, а до вузла не міг дістатись ніхто.
#
# Але перезапуск лікує лише зависання. Телефон у метро між станціями, ніч без
# Wi-Fi, демон, що чекає на control після відновлення мережі, — усе це не
# провина демона, і кожен «лікувальний» kill тут лише подовжує паузу, бо
# supervisor нарощує затримку. Тому: без uplink — не рахуємо взагалі (код 2);
# NoState/Starting при живому uplink — «чекає», рахуємо окремо і терпимо
# HEALTH_STARTING_MAX перевірок; і тільки Running-без-пінга або мовчазний
# сокет — справжній провал (код 1).
net_up() {
    { ip -4 route show table all; ip -6 route show table all; } 2>/dev/null \
        | grep -E '^default via' | grep -qvE ' dev (tun|tailscale|dummy|lo)'
}

health_ok() {
    if ! net_up; then
        health_why="немає uplink (default-маршруту) — демон не винен"
        return 2
    fi
    st=$(backend_state)
    case "$st" in
        Running) ;;
        NoState|Starting)
            health_why="BackendState=$st — чекає на control"
            return 2
            ;;
        *)
            health_why="BackendState=${st:-<сокет не відповідає>}"
            return 1
            ;;
    esac
    if [ -n "$HEALTH_PEER" ]; then
        # TSMP, а не disco: disco-пінг до peer-а, з яким лінк простоює, лишається без
        # відповіді (`timed out`), доки той сам не звернеться, — 40–47 хибних
        # `unhealthy` на добу і зайві перезапуски демона (edge-root, 09–11.12.2026).
        # TSMP іде крізь WireGuard і сам піднімає рукостискання: у мить провалу disco
        # він проходив. Заміряно 11.12.2026, слово власника того ж дня.
        if ! timeout 20 "$CLI" --socket="$SOCK" ping --tsmp -c 1 -- "$HEALTH_PEER" >/dev/null 2>&1; then
            health_why="немає відповіді від $HEALTH_PEER"
            return 1
        fi
    fi
    health_why=""
    return 0
}

# Моніторинг ніколи не має ламати те, що моніторить: кожна помилка тут
# ковтається, а push — best-effort.
push_kuma() {
    [ -n "$KUMA_PUSH_URL" ] || return 0
    if [ -n "$KUMA_VIA_SOCKS" ]; then
        /system/bin/curl -sS --max-time 15 --socks5-hostname "$KUMA_VIA_SOCKS" \
            -o /dev/null "$KUMA_PUSH_URL" 2>/dev/null
    else
        /system/bin/curl -sS --max-time 15 -o /dev/null "$KUMA_PUSH_URL" 2>/dev/null
    fi
    return 0
}

health_loop() {
    fails=0
    waiting=0
    healthy=unknown
    while true; do
        sleep "$HEALTH_INTERVAL"
        pid=$(pid_ours "$PIDFILE" tailscaled) || continue   # мертвим pid займається supervisor
        health_ok
        rc=$?
        if [ "$rc" -eq 0 ]; then
            if [ "$healthy" != "yes" ]; then
                hist "healthy (BackendState=Running${HEALTH_PEER:+, $HEALTH_PEER досяжний})"
                [ "$fails" -gt 0 ] && log "health: відновився після $fails пропуск(ів)"
                [ "$waiting" -gt 0 ] && log "health: дочекався після $waiting перевірок(и)"
                healthy=yes
            fi
            fails=0
            waiting=0
            push_kuma
        elif [ "$rc" -eq 2 ]; then
            # Не доказ хвороби: лічильник провалів не чіпаємо. Один рядок у лог
            # на початок паузи, а не на кожну хвилину під землею.
            waiting=$((waiting + 1))
            [ "$waiting" -eq 1 ] && log "health: пауза — $health_why"
            if [ "$waiting" -ge "$HEALTH_STARTING_MAX" ] && net_up; then
                log "health: $health_why уже $waiting перевірок при живому uplink — перезапускаю демон (pid $pid)"
                hist "перезапуск: завис у $health_why"
                kill "$pid" 2>/dev/null
                waiting=0
            fi
        else
            fails=$((fails + 1))
            log "health: $health_why ($fails/$HEALTH_FAILS)"
            if [ "$healthy" != "no" ]; then
                hist "unhealthy: $health_why"
                healthy=no
            fi
            if [ "$fails" -ge "$HEALTH_FAILS" ]; then
                log "health: перезапускаю демон (pid $pid) — $health_why"
                hist "перезапуск за результатом перевірки здоров'я: $health_why"
                kill "$pid" 2>/dev/null
                fails=0
            fi
        fi
    done
}

# Повернути попередній бінарник. Використовується, коли свіжий не може
# втриматись: сенс модуля — віддалений доступ, тож зламане оновлення не має
# права його відібрати, доки хтось не підійде до телефону.
roll_back() {
    [ -x "$PREV" ] || { log "rollback: немає $PREV, куди відкочуватись"; return 1; }
    if cmp -s "$BIN" "$PREV"; then
        log "rollback: попередній бінарник ідентичний — проблема не в бінарнику"
        return 1
    fi
    cp -f "$PREV" "$BIN.rb" 2>/dev/null || return 1
    chmod 0755 "$BIN.rb" 2>/dev/null
    mv -f "$BIN.rb" "$BIN" 2>/dev/null || return 1
    log "ROLLBACK: повернуто попередній tailscaled після повторних швидких провалів"
    hist "ROLLBACK до попереднього бінарника"
    return 0
}

supervise() {
    delay=$RESTART_MIN
    fastfails=0
    while true; do
        t0=$(date +%s)
        start_daemon
        log "tailscaled запущено (pid $daemon_pid, tun=$(tun_flag))"
        hist "daemon start (pid $daemon_pid)"
        wait "$daemon_pid"
        rc=$?
        up=$(( $(date +%s) - t0 ))
        hist "daemon exit rc=$rc after ${up}s"

        if [ "$up" -lt "$FAST_FAIL_SECS" ]; then
            fastfails=$((fastfails + 1))
            log "tailscaled вийшов rc=$rc через ${up}s — швидкий провал $fastfails/$ROLLBACK_FAILS"
        else
            fastfails=0
            [ "$up" -ge "$HEALTHY_AFTER" ] && delay=$RESTART_MIN
            log "tailscaled вийшов rc=$rc через ${up}s — перезапуск за ${delay}s"
        fi

        if [ "$fastfails" -ge "$ROLLBACK_FAILS" ] && roll_back; then
            fastfails=0
            delay=$RESTART_MIN
        fi

        sleep "$delay"
        delay=$((delay * 2))
        [ "$delay" -gt "$RESTART_MAX" ] && delay=$RESTART_MAX
    done
}

stop_all() {
    # Спершу supervisor, потім health-цикл, потім демон: убий демон, поки
    # supervisor ще живий, — і за секунду його перезапустять, що виглядає
    # точнісінько як зупинка, яка не спрацювала.
    for f in "$SUPFILE:$MODDIR/service.sh" "$HLTFILE:$MODDIR/service.sh" "$PIDFILE:tailscaled"; do
        pid=$(pid_ours "${f%%:*}" "${f#*:}") && kill "$pid" 2>/dev/null
        rm -f "${f%%:*}"
    done
    log "зупинено на вимогу"
    hist "зупинено на вимогу"
}

# ----- точки входу ------------------------------------------------------------

case "$1" in
    stop)
        stop_all
        exit 0
        ;;
    status)
        "$CLI" --socket="$SOCK" status 2>&1
        exit $?
        ;;
    health)
        if health_ok; then echo "healthy"; exit 0; else echo "unhealthy: $health_why"; exit 1; fi
        ;;
    rollback)
        roll_back && echo "відкочено; перезапусти демон, щоб він підхопив бінарник"
        exit $?
        ;;
esac

mkdir -p "$STATE" && chmod 700 "$STATE"
rotate_log "$HIST" 256
# Лог модуля отримує рядок на кожну провалену перевірку; телефон, що провів
# ніч офлайн, пише їх сотнями, а більше ніхто його ніколи не підрізав.
rotate_log "$LOG" 512

if [ ! -x "$BIN" ]; then
    log "немає tailscaled у $BIN — нічого запускати"
    exit 0
fi

if pid_ours "$SUPFILE" "$MODDIR/service.sh" >/dev/null; then
    log "supervisor уже працює — нічого робити"
    exit 0
fi

# Навмисно НЕ чекаємо ні sys.boot_completed, ні першого розблокування: уся
# цінність модуля — бути в tailnet раніше, ніж станеться будь-що з цього.
log "=== boot: запускаю supervisor (tun=$(tun_flag)) ==="
hist "=== boot ==="
supervise &
echo $! > "$SUPFILE"
health_loop &
echo $! > "$HLTFILE"
