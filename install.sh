#!/bin/sh
# =============================================================================
#  keenetic-tailscale: удалённый доступ к Keenetic / KeeneticOS + Entware
#  через Tailscale и собственный Headscale (без белого IP и без KeenDNS).
#
#  Запуск на роутере (SSH Entware, root):
#    curl -fsSL https://raw.githubusercontent.com/AleKras-93/remote-access-to-routers/master/install.sh | sh
#  или, если curl не работает:
#    wget -qO /tmp/kts.sh https://raw.githubusercontent.com/AleKras-93/remote-access-to-routers/master/install.sh && sh /tmp/kts.sh
#
#  Подкоманды:  sh install.sh [install|serve|status|doctor|update|uninstall|help]
#
#  Скрипт никогда не сохраняет и не выводит в лог ключи, пароли и secret Mihomo.
# =============================================================================

SCRIPT_VERSION="1.2.1"

# ---- Параметры по умолчанию (можно переопределить переменными окружения) ----
DEFAULT_HS_URL="https://headscale.tuttamdns.ru"
DEFAULT_HS_USER="alekras"
DEFAULT_TS_DOMAIN="tailnet.tuttamdns.ru"
ENV_HS_URL="${HS_URL:-}"; ENV_HS_USER="${HS_USER:-}"; ENV_TS_DOMAIN="${TS_DOMAIN:-}"
HS_URL="${HS_URL:-$DEFAULT_HS_URL}"
HS_USER="${HS_USER:-$DEFAULT_HS_USER}"
TS_DOMAIN="${TS_DOMAIN:-$DEFAULT_TS_DOMAIN}"
ASSUME_YES="${ASSUME_YES:-0}"          # 1 = принимать ответы по умолчанию без вопросов
TS_TRACK="${TS_TRACK:-stable}"         # stable | unstable (для статических бинарников)

CONF_DIR=/opt/etc/keenetic-tailscale
CONF_FILE=$CONF_DIR/config
BACKUP_DIR=$CONF_DIR/backup
SUMMARY_FILE=$CONF_DIR/summary.txt
LOG=/opt/var/log/keenetic-tailscale.log
WORK=/opt/tmp/keenetic-tailscale
INIT=/opt/etc/init.d/S06tailscaled
STATE_DIR=/opt/var/lib/tailscale
WATCHDOG=/opt/bin/keenetic-tailscale-watchdog
LAN_HELPER=/opt/bin/keenetic-tailscale-lan-refresh
LAN_RULES=$CONF_DIR/lan-serve-rules
LAN_CRON_MARK='# keenetic-tailscale-lan-refresh'

export PATH=/opt/sbin:/opt/bin:/usr/sbin:/usr/bin:/sbin:/bin
SELF_URL=https://raw.githubusercontent.com/AleKras-93/remote-access-to-routers/master/install.sh
# Как подсказывать повторный запуск: при "curl | sh" в $0 нет пути к файлу
case "$0" in */*.sh|*.sh) SELF="sh $0" ;; *) SELF="curl -fsSL $SELF_URL | sh -s --" ;; esac

# ------------------------------- Вывод ---------------------------------------
if [ -t 1 ]; then
  C_R=$(printf '\033[31m'); C_G=$(printf '\033[32m'); C_Y=$(printf '\033[33m')
  C_B=$(printf '\033[36m'); C_W=$(printf '\033[1m');  C_0=$(printf '\033[0m')
else
  C_R=; C_G=; C_Y=; C_B=; C_W=; C_0=
fi

log()  { [ -n "$LOG_READY" ] && printf '%s %s\n' "$(date '+%Y-%m-%d %H:%M:%S' 2>/dev/null)" "$*" >>"$LOG" 2>/dev/null; return 0; }
say()  { printf '%s\n' "$*"; log "$*"; }
info() { printf '%s[i]%s %s\n' "$C_B" "$C_0" "$*"; log "INFO  $*"; }
ok()   { printf '%s[ok]%s %s\n' "$C_G" "$C_0" "$*"; log "OK    $*"; }
warn() { printf '%s[!]%s %s\n' "$C_Y" "$C_0" "$*"; log "WARN  $*"; }
err()  { printf '%s[x]%s %s\n' "$C_R" "$C_0" "$*" >&2; log "ERROR $*"; }
die()  { err "$*"; cleanup; exit 1; }
step() { printf '\n%s==> %s%s\n' "$C_W" "$*" "$C_0"; log "STEP  $*"; }
have() { command -v "$1" >/dev/null 2>&1; }

cleanup() {
  [ "$HAVE_TTY" = 1 ] && { stty echo </dev/tty; } >/dev/null 2>&1
  rm -f "$WORK/authkey" "$WORK/lock/pid" 2>/dev/null
  rmdir "$WORK/lock" 2>/dev/null
  return 0
}
trap 'cleanup; exit 130' INT TERM

# ------------------------------ Ввод -----------------------------------------
# Скрипт может быть запущен через "curl | sh", поэтому вопросы читаем из /dev/tty.
if ( : </dev/tty ) 2>/dev/null; then HAVE_TTY=1; else HAVE_TTY=0; fi

_read_tty() {
  IFS= read -r _line </dev/tty || die "Терминал недоступен (сессия прервана?). Остановлено, чтобы не принимать ответы вслепую."
}

# ask VAR "Вопрос" "по умолчанию"
ask() {
  _av=$1; _aq=$2; _ad=$3
  if [ "$ASSUME_YES" = 1 ] || [ "$HAVE_TTY" != 1 ]; then
    [ -n "$_ad" ] || die "Нет ответа на «$_aq» в неинтерактивном режиме. Задайте значение переменной окружения."
    eval "$_av=\$_ad"; log "ASK   $_aq -> $_ad (по умолчанию)"; return 0
  fi
  if [ -n "$_ad" ]; then printf '%s?%s %s [%s%s%s — Enter]: ' "$C_Y" "$C_0" "$_aq" "$C_G" "$_ad" "$C_0" >/dev/tty
  else printf '%s?%s %s: ' "$C_Y" "$C_0" "$_aq" >/dev/tty; fi
  _read_tty
  [ -n "$_line" ] || _line=$_ad
  eval "$_av=\$_line"; log "ASK   $_aq -> $_line"
}

# ask_choice VAR "Вопрос" "по умолчанию" "вариант1 вариант2 ..." — переспрашивает до корректного ответа
ask_choice() {
  while :; do
    ask "$1" "$2" "$3"
    eval "_cv=\$$1"
    case " $4 " in *" $_cv "*) return 0 ;; esac
    warn "Введите один из вариантов: $4"
    [ "$ASSUME_YES" = 1 ] || [ "$HAVE_TTY" != 1 ] && die "Некорректное значение «$_cv»"
  done
}

# yesno "Вопрос" y|n  -> код возврата 0 (да) / 1 (нет)
yesno() {
  _yq=$1; _yd=${2:-y}
  if [ "$ASSUME_YES" = 1 ] || [ "$HAVE_TTY" != 1 ]; then [ "$_yd" = y ]; return; fi
  if [ "$_yd" = y ]; then _yh="${C_G}Y${C_0}/n"; else _yh="y/${C_G}N${C_0}"; fi
  while :; do
    printf '%s?%s %s [%s — Enter]: ' "$C_Y" "$C_0" "$_yq" "$_yh" >/dev/tty
    _read_tty
    [ -n "$_line" ] || _line=$_yd
    # Ответы латиницей y/n. «н»/«т» — те же клавиши Y/N в русской раскладке.
    case "$_line" in
      y|Y|yes|Yes|YES|н|Н) log "ASK   $_yq -> y"; return 0 ;;
      n|N|no|No|NO|т|Т)    log "ASK   $_yq -> n"; return 1 ;;
    esac
    printf '    Введите y или n\n' >/dev/tty
  done
}

# ---------------------------- Прогресс ---------------------------------------
# spin_wait PID "Сообщение" [файл] [ожидаемый_размер_байт]
# Крутит индикатор и счётчик секунд, пока процесс жив; для загрузки показывает объём.
spin_wait() {
  _sp_pid=$1; _sp_msg=$2; _sp_file=$3; _sp_total=$4; _sp_t=0
  while kill -0 "$_sp_pid" 2>/dev/null; do
    if [ -t 1 ]; then
      case $((_sp_t % 4)) in 0) _c='|' ;; 1) _c='/' ;; 2) _c='-' ;; *) _c='\' ;; esac
      _extra=
      if [ -n "$_sp_file" ] && [ -e "$_sp_file" ]; then
        if [ -d "$_sp_file" ]; then _sz=$(( $(du -sk "$_sp_file" 2>/dev/null | awk '{print $1+0}') * 1024 ))
        else _sz=$(wc -c <"$_sp_file" 2>/dev/null | tr -d ' '); fi
        [ -n "$_sz" ] || _sz=0
        if [ -n "$_sp_total" ] && [ "$_sp_total" -gt 0 ] 2>/dev/null; then
          _pct=$(( _sz * 100 / _sp_total )); [ "$_pct" -gt 100 ] && _pct=100
          _extra=" — $(( _sz / 1048576 ))/$(( _sp_total / 1048576 )) МБ (${_pct}%)"
        else
          _extra=" — $(( _sz / 1048576 )) МБ"
        fi
      fi
      printf '\r\033[K    %s %s%s  %dс' "$_c" "$_sp_msg" "$_extra" "$_sp_t"
    elif [ $((_sp_t % 10)) = 0 ]; then
      printf '    ... %s (%dс)\n' "$_sp_msg" "$_sp_t"
    fi
    sleep 1; _sp_t=$((_sp_t + 1))
  done
  [ -t 1 ] && printf '\r\033[K'
  SPIN_SECONDS=$_sp_t
}

# tick "Сообщение" секунды — одна строка индикатора для циклов ожидания
tick() {
  [ -t 1 ] || { [ $(( $2 % 30 )) = 0 ] && printf '    ... %s (%dс)\n' "$1" "$2"; return 0; }
  case $(( $2 % 4 )) in 0) _c='|' ;; 1) _c='/' ;; 2) _c='-' ;; *) _c='\' ;; esac
  printf '\r\033[K    %s %s  %d:%02d' "$_c" "$1" $(( $2 / 60 )) $(( $2 % 60 ))
}
tick_clear() { [ -t 1 ] && printf '\r\033[K'; return 0; }

# spin_run "Сообщение" команда [аргументы] — выполнить в фоне с индикатором.
# Вывод команды сохраняется в $WORK/spin.out; при ошибке показываются последние строки.
# Перед вызовом можно задать SPIN_FILE (файл/каталог загрузки) и SPIN_TOTAL (байт) — будет показан объём.
spin_run() {
  _sr_msg=$1; shift
  "$@" >"$WORK/spin.out" 2>&1 &
  _sr_pid=$!
  spin_wait "$_sr_pid" "$_sr_msg" "$SPIN_FILE" "$SPIN_TOTAL"
  SPIN_FILE=; SPIN_TOTAL=
  wait "$_sr_pid"; _sr_rc=$?
  cat "$WORK/spin.out" >>"$LOG" 2>/dev/null
  if [ "$_sr_rc" = 0 ]; then
    ok "$_sr_msg — готово (${SPIN_SECONDS}с)"
  else
    err "$_sr_msg — ошибка (код $_sr_rc). Последние строки:"
    tail -n 8 "$WORK/spin.out" | sed 's/^/    /'
  fi
  return "$_sr_rc"
}

# ask_secret VAR "Вопрос" — ввод без эха, в лог не пишется
ask_secret() {
  [ "$HAVE_TTY" = 1 ] || die "Для ввода ключа нужен интерактивный терминал (или задайте TS_AUTHKEY)."
  printf '%s?%s %s: ' "$C_Y" "$C_0" "$2" >/dev/tty
  stty -echo </dev/tty 2>/dev/null
  _read_tty
  stty echo </dev/tty 2>/dev/null
  printf '\n' >/dev/tty
  eval "$1=\$_line"
}

pause_enter() {
  [ "$HAVE_TTY" = 1 ] && [ "$ASSUME_YES" != 1 ] || return 0
  printf '%s\n' "${1:-Нажмите Enter для продолжения...}" >/dev/tty; _read_tty
}

# ---------------------------- Утилиты ----------------------------------------
# На части MIPSel-устройств /opt/bin/grep падает с "Bus error" — подбираем рабочий grep.
pick_grep() {
  for _g in "/bin/busybox grep" "/opt/bin/busybox grep" "grep" "/opt/bin/grep"; do
    if ( echo "ab" | $_g -Eq 'a|x' ) >/dev/null 2>&1; then GREP=$_g; return 0; fi
  done
  echo "Не найден работающий grep" >&2; exit 1
}

ver_ge() { # $1 >= $2 ?
  awk -v a="$1" -v b="$2" 'BEGIN{split(a,x,".");split(b,y,".");
    for(i=1;i<=3;i++){xi=x[i]+0;yi=y[i]+0;if(xi>yi)exit 0;if(xi<yi)exit 1}exit 0}'
}

valid_ip() {
  echo "$1" | $GREP -Eq '^([0-9]{1,3}\.){3}[0-9]{1,3}$' || return 1
  _ifs=$IFS; IFS=.; set -- $1; IFS=$_ifs
  for _o in "$@"; do [ "$_o" -le 255 ] || return 1; done
}

valid_hostname() { echo "$1" | $GREP -Eq '^[a-z0-9]([a-z0-9-]{0,61}[a-z0-9])?$'; }
valid_port()     { echo "$1" | $GREP -Eq '^[0-9]{1,5}$' && [ "$1" -ge 1 ] && [ "$1" -le 65535 ]; }

slugify() {
  echo "$1" | tr 'A-Z' 'a-z' | sed 's/[^a-z0-9]/-/g; s/--*/-/g; s/^-//; s/-$//' | cut -c1-40 | sed 's/-$//'
}

kb_to_mb() { echo $(( ($1 + 1023) / 1024 )); }

backup_file() {
  [ -f "$1" ] || return 0
  mkdir -p "$BACKUP_DIR"
  _bn="$BACKUP_DIR/$(basename "$1").$(date +%Y%m%d-%H%M%S 2>/dev/null || echo bak)"
  cp -p "$1" "$_bn" && info "Резервная копия: $_bn"
}

# ----------------------------- Загрузка --------------------------------------
detect_fetch() {
  FETCH=
  if have curl && curl --version >/dev/null 2>&1; then FETCH=curl; return 0; fi
  if have curl; then
    warn "curl установлен, но не запускается (частый случай после частичного обновления Entware)."
    opkg status curl libcurl libnghttp2 2>/dev/null | $GREP -E '^(Package|Version|Status):' | sed 's/^/    /'
    if yesno "Попробовать доустановить зависимости curl (opkg install libnghttp2 libcurl), без массового upgrade?" y; then
      spin_run "Обновление списка пакетов Entware" opkg update
      spin_run "Установка libnghttp2 libcurl" opkg install libnghttp2 libcurl
      if curl --version >/dev/null 2>&1; then ok "curl снова работает"; FETCH=curl; return 0; fi
      warn "curl по-прежнему не запускается — использую wget."
    fi
  fi
  if have wget; then FETCH=wget; return 0; fi
  if yesno "Нет ни curl, ни wget. Установить curl через opkg?" y; then
    spin_run "Обновление списка пакетов Entware" opkg update
    spin_run "Установка curl" opkg install curl && FETCH=curl && return 0
  fi
  die "Нечем скачивать файлы (нет curl/wget)."
}

fetch() { # url outfile ("-" = stdout)
  case "$FETCH" in
    curl) curl -fsSL --connect-timeout 15 --retry 2 -o "$2" "$1" ;;
    wget) wget -q -T 20 -O "$2" "$1" ;;
  esac
}

http_headers() { # url (без проверки сертификата — нужно для проверки часов)
  case "$FETCH" in
    curl) curl -skIL --max-time 15 "$1" 2>/dev/null ;;
    wget) wget -S --spider --no-check-certificate -T 15 "$1" 2>&1 || wget -S --spider -T 15 "$1" 2>&1 ;;
  esac | tr -d '\r'
}

http_code() { # url -> код ответа или 000 (с проверкой сертификата)
  case "$FETCH" in
    curl) curl -s -o /dev/null -m 10 -w '%{http_code}' "$1" 2>/dev/null || true ;;
    wget) wget -S --spider -T 10 "$1" 2>&1 | awk '/HTTP\//{c=$2} END{print (c?c:"000")}' ;;
  esac
}

remote_size() { # url -> байты (Content-Length) или пусто
  http_headers "$1" | $GREP -i '^ *content-length:' | tail -n1 | awk '{print $2}'
}

# --------------------------- Сбор сведений -----------------------------------
detect_platform() {
  IS_KEENETIC=0; MODEL=; DEVICE=; RELEASE=; HW_ID=
  if have ndmc; then
    _v=$(ndmc -c "show version" 2>/dev/null)
    if [ -n "$_v" ]; then
      IS_KEENETIC=1
      MODEL=$(echo "$_v"   | sed -n 's/^[[:space:]]*model:[[:space:]]*//p'   | head -n1)
      DEVICE=$(echo "$_v"  | sed -n 's/^[[:space:]]*device:[[:space:]]*//p'  | head -n1)
      RELEASE=$(echo "$_v" | sed -n 's/^[[:space:]]*release:[[:space:]]*//p' | head -n1)
      HW_ID=$(echo "$_v"   | sed -n 's/^[[:space:]]*hw_id:[[:space:]]*//p'   | head -n1)
    fi
  fi
}

detect_arch() {
  UNAME_M=$(uname -m 2>/dev/null)
  ENTWARE_ARCH=$(opkg print-architecture 2>/dev/null | awk '$1=="arch" && $2!="all" && $2!="noarch" { if ($3+0 >= best) { best=$3+0; a=$2 } } END { print a }')
  ENDIAN=little
  [ "$(printf '\001\000' | od -An -tu2 2>/dev/null | tr -d ' ')" = 256 ] && ENDIAN=big
  case "$ENTWARE_ARCH" in
    aarch64*)        TS_GOARCH=arm64 ;;
    mipsel*)         TS_GOARCH=mipsle ;;
    mips-*|mips_*)   TS_GOARCH=mips ;;
    armv7*|armv5*|arm*) TS_GOARCH=arm ;;
    x64*|x86_64*)    TS_GOARCH=amd64 ;;
    *) case "$UNAME_M" in
         aarch64|arm64) TS_GOARCH=arm64 ;;
         mips*) if [ "$ENDIAN" = little ]; then TS_GOARCH=mipsle; else TS_GOARCH=mips; fi ;;
         arm*)  TS_GOARCH=arm ;;
         x86_64) TS_GOARCH=amd64 ;;
         *) TS_GOARCH= ;;
       esac ;;
  esac
}

detect_resources() {
  MEM_TOTAL_KB=$(awk '/^MemTotal:/{print $2}' /proc/meminfo)
  MEM_AVAIL_KB=$(awk '/^MemAvailable:/{print $2}' /proc/meminfo)
  [ -n "$MEM_AVAIL_KB" ] || MEM_AVAIL_KB=$(awk '/^(MemFree|Buffers|Cached):/{s+=$2} END{print s}' /proc/meminfo)
  SWAP_TOTAL_KB=$(awk '/^SwapTotal:/{print $2}' /proc/meminfo)
  OPT_AVAIL_KB=$(df -k /opt 2>/dev/null | awk 'NR>1{v=$(NF-2)} END{print v+0}')
  OPT_TOTAL_KB=$(df -k /opt 2>/dev/null | awk 'NR>1{v=$(NF-4)} END{print v+0}')
  TMP_AVAIL_KB=$(df -k /tmp 2>/dev/null | awk 'NR>1{v=$(NF-2)} END{print v+0}')
  OPT_FSTYPE=$(awk '$2=="/opt"{t=$3} END{print t}' /proc/mounts)
  OPT_DEV=$(awk '$2=="/opt"{d=$1} END{print d}' /proc/mounts)
  OPT_INTERNAL=0
  case "$OPT_FSTYPE" in ubifs|jffs2|squashfs|overlay) OPT_INTERNAL=1 ;; esac
  case "$OPT_DEV" in *ubi*|*mtd*) OPT_INTERNAL=1 ;; esac
  if [ -c /dev/net/tun ]; then HAS_TUN=1; else HAS_TUN=0; fi
}

detect_tailscale() {
  TS=; TSD=; TS_VER=; TS_PKG_VER=; TS_SOURCE=none
  for _p in /opt/bin/tailscale /opt/sbin/tailscale; do [ -x "$_p" ] && { TS=$_p; break; }; done
  for _p in /opt/sbin/tailscaled /opt/bin/tailscaled; do [ -x "$_p" ] && { TSD=$_p; break; }; done
  TS_PKG_VER=$(opkg status tailscale 2>/dev/null | sed -n 's/^Version: //p')
  if [ -n "$TS_PKG_VER" ]; then TS_SOURCE=opkg
  elif [ -n "$TS" ] && [ -f "$CONF_DIR/static" ]; then TS_SOURCE=static
  elif [ -n "$TS" ]; then TS_SOURCE=foreign; fi
  [ -n "$TS" ] && TS_VER=$("$TS" version 2>/dev/null | head -n1 | sed 's/-.*//')
  TSD_PIDS=$(pidof tailscaled 2>/dev/null)
  TSD_COUNT=$(echo $TSD_PIDS | wc -w | tr -d ' ')
  TS_INITS=$($GREP -l 'tailscaled' /opt/etc/init.d/S* 2>/dev/null | tr '\n' ' ')
  TS_STATE=; TS_SELF_IP=; TS_SELF_DNS=; TS_CONTROL=
  if [ -n "$TS" ] && [ "$TSD_COUNT" -gt 0 ]; then
    _j=$("$TS" status --json --peers=false 2>/dev/null)
    TS_STATE=$(echo "$_j" | sed -n 's/.*"BackendState": *"\([^"]*\)".*/\1/p' | head -n1)
    TS_SELF_DNS=$(echo "$_j" | sed -n 's/.*"DNSName": *"\([^"]*\)".*/\1/p' | head -n1 | sed 's/\.$//')
    TS_SELF_IP=$("$TS" ip -4 2>/dev/null | head -n1)
    TS_CONTROL=$("$TS" debug prefs 2>/dev/null | sed -n 's/.*"ControlURL": *"\([^"]*\)".*/\1/p' | head -n1)
  fi
}

backend_state() {
  "$TS" status --json --peers=false 2>/dev/null | sed -n 's/.*"BackendState": *"\([^"]*\)".*/\1/p' | head -n1
}

same_server() {
  [ -n "$TS_CONTROL" ] || return 1
  [ "$(echo "$TS_CONTROL" | sed 's#/*$##')" = "$(echo "$HS_URL" | sed 's#/*$##')" ]
}

detect_lan() {
  LAN_IP=; LAN_CIDR=
  if have ndmc; then
    LAN_IP=$(ndmc -c "show interface Bridge0" 2>/dev/null | awk '$1=="address:"{print $2; exit}')
  fi
  [ -n "$LAN_IP" ] || LAN_IP=$(ip -4 addr show br0 2>/dev/null | awk '/inet /{split($2,a,"/");print a[1];exit}')
  LAN_CIDR=$(ip -4 route show dev br0 2>/dev/null | awk '$1 ~ /\// && $0 !~ / via / {print $1; exit}')
  LAN_MAC=$(cat /sys/class/net/br0/address 2>/dev/null)
  # Не CGNAT ли у провайдера (100.64.0.0/10 пересекается с адресами Tailscale)
  WAN_CGNAT=$(ip -4 addr 2>/dev/null | awk '/inet 100\./{split($2,a,"/"); split(a[1],o,"."); if (o[2]>=64 && o[2]<=127 && $NF !~ /tailscale|opkgtun/) print a[1]" ("$NF")"}' | head -n1)
}

# Таблица слушающих TCP-портов: "порт адрес процесс"
scan_ports() {
  LISTEN_TABLE=$( (netstat -lntp 2>/dev/null || netstat -lnt 2>/dev/null) | awk '
    $1 ~ /^tcp/ && $6=="LISTEN" {
      n=split($4,a,":"); p=a[n]; addr=substr($4,1,length($4)-length(p)-1);
      prog=($7=="" ? "-" : $7); sub(/^[0-9]+\//,"",prog);
      if (!(p in A)) { A[p]=addr; P[p]=prog } else if (index(","A[p]",", ","addr",")==0) A[p]=A[p]","addr }
    END { for (p in A) print p" "A[p]" "P[p] }' | sort -n -k1,1)
}

port_listening() { echo "$LISTEN_TABLE" | awk -v p="$1" '$1==p{f=1} END{exit !f}'; }
port_prog()      { echo "$LISTEN_TABLE" | awk -v p="$1" '$1==p{print $3; exit}'; }
# Куда проксировать: если сервис слушает только 127.0.0.1 — на него, иначе на LAN IP
# Сервис на всех адресах (0.0.0.0 / ::) доступен через 127.0.0.1 — такое правило Serve
# не зависит от смены LAN-адреса. Веб-интерфейс Keenetic слушает отдельные адреса
# и на 127.0.0.1 отвечает 403, поэтому для него остаётся LAN-адрес.
# Второй аргумент "http": адрес 127.0.0.1 выбирается, только если сервис на нём
# действительно отвечает (не 403 и не ошибка соединения).
port_target_host() {
  _addrs=",$(echo "$LISTEN_TABLE" | awk -v p="$1" '$1==p{print $2; exit}'),"
  case "$_addrs" in
    *,0.0.0.0,*|*,::,*|*,\*,*)
      if [ "$2" = http ] && [ -n "$FETCH" ]; then
        case "$(http_code "http://127.0.0.1:$1/")" in 000|403|"") echo "$LAN_IP"; return ;; esac
      fi
      echo 127.0.0.1 ;;
    *",$LAN_IP,"*) echo "$LAN_IP" ;;
    *,127.*|*,::1,*) echo 127.0.0.1 ;;
    *) echo "$LAN_IP" ;;
  esac
}

detect_proxy_stack() {
  PROXY_STACK=
  for _p in mihomo xray sing-box clash; do pidof "$_p" >/dev/null 2>&1 && PROXY_STACK="$PROXY_STACK $_p"; done
  PROXY_STACK=${PROXY_STACK# }
}

check_session() {
  OVER_TS=0
  _cip=${SSH_CLIENT%% *}
  case "$_cip" in
    100.*) _o2=$(echo "$_cip" | cut -d. -f2); [ "$_o2" -ge 64 ] 2>/dev/null && [ "$_o2" -le 127 ] && OVER_TS=1 ;;
  esac
  if [ "$OVER_TS" = 1 ]; then
    warn "Вы подключены к роутеру через Tailscale ($_cip)."
    warn "Перезапуск/переустановка tailscaled оборвёт эту сессию. Критичные шаги будут выполнены в фоне,"
    warn "но лучше иметь запасной доступ (LAN, другой узел, KeenDNS) на время работ."
  fi
}

# ----------------------------- Проверки --------------------------------------
check_time() {
  step "Проверка времени"
  _now=$(date -u +%s)
  _hdr=$(http_headers "$HS_URL" | $GREP -i '^ *date:' | tail -n1 | sed 's/^[^:]*:[[:space:]]*//')
  _remote=
  if [ -n "$_hdr" ]; then
    _remote=$(date -u -d "$_hdr" +%s 2>/dev/null) ||
    _remote=$(date -u -D '%a, %d %b %Y %H:%M:%S GMT' -d "$_hdr" +%s 2>/dev/null) || _remote=
  fi
  say "    Время роутера (UTC): $(date -u '+%Y-%m-%d %H:%M:%S')"
  if [ -z "$_remote" ]; then
    _year=$(date -u +%Y)
    if [ "$_year" -lt 2025 ]; then
      warn "Часы роутера явно сбиты (год $_year). TLS к Headscale и загрузка пакетов не будут работать."
      warn "Включите NTP: веб-интерфейс → Общие настройки → Дата и время (или дождитесь синхронизации)."
      yesno "Продолжить всё равно?" n || die "Остановлено: неверное время."
    else
      warn "Не удалось сверить время с сервером (нет заголовка Date). Год $_year — выглядит правдоподобно."
    fi
    return 0
  fi
  _diff=$(( _now - _remote )); [ "$_diff" -lt 0 ] && _diff=$(( -_diff ))
  say "    Время сервера  (UTC): $(date -u -d "@$_remote" '+%Y-%m-%d %H:%M:%S' 2>/dev/null || echo "$_hdr")"
  if [ "$_diff" -le 120 ]; then ok "Время в порядке (расхождение ${_diff} с)"; return 0; fi
  warn "Расхождение часов: ${_diff} с. Это ломает TLS и регистрацию узла."
  if yesno "Установить время роутера по серверу Headscale (разово)?" y; then
    if date -u -s "@$_remote" >/dev/null 2>&1 || date -u -s "$(date -u -d "@$_remote" '+%Y-%m-%d %H:%M:%S' 2>/dev/null)" >/dev/null 2>&1; then
      ok "Время установлено: $(date -u '+%Y-%m-%d %H:%M:%S') UTC"
    else
      warn "Не удалось установить время командой date."
    fi
  fi
  warn "Чтобы проблема не вернулась после перезагрузки, проверьте NTP в KeeneticOS (Дата и время)."
}

check_headscale() {
  step "Проверка доступности Headscale"
  _host=$(echo "$HS_URL" | sed 's#^[a-z]*://##; s#[/:].*##')
  _code=$(http_code "$HS_URL/health")
  case "$_code" in
    2*|3*|4*) ok "$HS_URL отвечает (HTTP $_code)"; return 0 ;;
  esac
  err "$HS_URL не отвечает (код: ${_code:-нет})."
  if have nslookup; then nslookup "$_host" 2>&1 | tail -n 4 | sed 's/^/    /'; fi
  say "    Возможные причины: DNS роутера, неверное время, блокировка, прокси (XKeen/Mihomo)"
  say "    перехватывает трафик самого роутера, VPS недоступен."
  yesno "Продолжить без подтверждённой связи с Headscale?" n || die "Остановлено: Headscale недоступен."
}

# Оценка места: (размер архива * 3 + 10 МБ запаса). Если размер неизвестен — 80 МБ.
check_space() { # $1 = размер загрузки в байтах (может быть пустым)
  if [ -n "$1" ] && [ "$1" -gt 0 ] 2>/dev/null; then
    NEED_KB=$(( $1 / 1024 * 3 + 10240 ))
  else
    NEED_KB=81920
  fi
  # Уже установленные бинарники будут заменены — их объём тоже считаем доступным
  _old_kb=0
  for _f in "$TS" "$TSD"; do [ -n "$_f" ] && [ -f "$_f" ] && [ ! -L "$_f" ] && _old_kb=$(( _old_kb + $(du -k "$_f" | awk '{print $1}') )); done
  _free_kb=$(( OPT_AVAIL_KB + _old_kb ))
  say "    Требуется на /opt: ~$(kb_to_mb $NEED_KB) МБ, свободно: $(kb_to_mb "$OPT_AVAIL_KB") МБ$([ "$_old_kb" -gt 0 ] && echo " (+$(kb_to_mb $_old_kb) МБ текущей версии)")"
  if [ "$_free_kb" -lt "$NEED_KB" ]; then
    err "Недостаточно места на /opt для установки Tailscale."
    say "    Освободите место (opkg list-installed, удаление ненужных пакетов, кеш /opt/tmp)"
    say "    или перенесите Entware на USB-накопитель."
    return 1
  fi
  ok "Места достаточно"
}

check_memory() {
  _mt=$(kb_to_mb "$MEM_TOTAL_KB"); _ma=$(kb_to_mb "$MEM_AVAIL_KB"); _sw=$(kb_to_mb "${SWAP_TOTAL_KB:-0}")
  say "    ОЗУ: всего ${_mt} МБ, доступно ${_ma} МБ, swap ${_sw} МБ"
  LOW_RAM=0
  if [ "$MEM_TOTAL_KB" -lt 200000 ] || [ "$MEM_AVAIL_KB" -lt 60000 ]; then
    LOW_RAM=1
    warn "Мало оперативной памяти: tailscaled обычно занимает 30–60 МБ."
    warn "Риск OOM (роутер убьёт процесс или перезагрузится). Рекомендуется swap на USB и ограничение памяти Go."
  else
    ok "Оперативной памяти достаточно"
  fi
}

# ---------------------------- Установка --------------------------------------
opkg_try() { opkg --tmp-dir "$WORK" "$@" 2>&1 || opkg "$@" 2>&1; }

install_opkg() {
  step "Установка Tailscale из репозитория Entware"
  _size=$(opkg info tailscale 2>/dev/null | sed -n 's/^Size: *//p' | head -n1)
  check_space "$_size" || return 1
  if [ -n "$_size" ] && [ "$TMP_AVAIL_KB" -lt $(( _size / 1024 + 4096 )) ]; then
    info "В /tmp (ОЗУ) мало места — пакет будет скачан во временный каталог на /opt."
  fi
  if [ -f "$CONF_DIR/static" ] || [ -x /opt/sbin/tailscaled ]; then
    info "Удаляю ранее установленную статическую сборку (/opt/sbin/tailscaled), чтобы не было двух версий."
    service_stop; backup_file "$INIT"
    rm -f /opt/sbin/tailscaled /opt/sbin/tailscaled.prev /opt/bin/tailscale.prev "$CONF_DIR/static"
    $GREP -q 'keenetic-tailscale' "$INIT" 2>/dev/null && rm -f "$INIT"
  fi
  rm -rf "$WORK/opkg-dl"; mkdir -p "$WORK/opkg-dl"
  SPIN_FILE="$WORK/opkg-dl"; SPIN_TOTAL=$_size
  spin_run "Скачивание и установка пакета tailscale${_size:+ ($(( _size / 1048576 )) МБ)}" \
    sh -c "opkg --tmp-dir '$WORK/opkg-dl' install tailscale || opkg install tailscale"
  rm -rf "$WORK/opkg-dl"
  detect_tailscale
  [ -n "$TS" ] && [ -n "$TSD" ] || { err "Пакет tailscale не установился."; return 1; }
  rm -f "$CONF_DIR/static"
  ok "Установлен tailscale $TS_VER (opkg)"
}

static_latest_version() {
  fetch "https://pkgs.tailscale.com/$TS_TRACK/?mode=json" - 2>/dev/null |
    sed -n 's/.*"TarballsVersion": *"\([^"]*\)".*/\1/p' | head -n1
}

install_static() {
  step "Установка официальных статических бинарников Tailscale ($TS_GOARCH)"
  [ -n "$TS_GOARCH" ] || { err "Неизвестная архитектура — статическая сборка не подобрана."; return 1; }
  _ver=$(static_latest_version)
  if [ -z "$_ver" ]; then
    warn "Не удалось узнать последнюю версию с pkgs.tailscale.com."
    ask _ver "Укажите версию вручную (например 1.90.6)" ""
  fi
  _url="https://pkgs.tailscale.com/$TS_TRACK/tailscale_${_ver}_${TS_GOARCH}.tgz"
  info "Источник: $_url"
  _rsize=$(remote_size "$_url")
  check_space "$_rsize" || return 1
  rm -rf "$WORK/static"; mkdir -p "$WORK/static"
  SPIN_FILE="$WORK/static/ts.tgz"; SPIN_TOTAL=$_rsize
  spin_run "Скачивание tailscale_${_ver}_${TS_GOARCH}.tgz" fetch "$_url" "$WORK/static/ts.tgz" || { err "Не удалось скачать архив."; return 1; }
  spin_run "Распаковка архива" tar -xzf "$WORK/static/ts.tgz" -C "$WORK/static" || { err "Не удалось распаковать архив."; return 1; }
  rm -f "$WORK/static/ts.tgz"
  _d=$(ls -d "$WORK/static"/tailscale_* 2>/dev/null | head -n1)
  [ -x "$_d/tailscaled" ] && [ -x "$_d/tailscale" ] || { err "В архиве нет бинарников."; return 1; }
  if ! "$_d/tailscaled" --version >/dev/null 2>&1; then
    err "Бинарник для $TS_GOARCH не запускается на этом CPU (FPU/ABI). Установка остановлена."
    return 1
  fi
  [ -n "$TSD_COUNT" ] && [ "$TSD_COUNT" -gt 0 ] && service_stop
  if [ "$TS_SOURCE" = opkg ]; then
    info "Удаляю пакет Entware tailscale, чтобы не было двух версий (состояние в $STATE_DIR сохраняется)."
    backup_file "$INIT"
    opkg remove tailscale >/dev/null 2>&1
    rm -f "$INIT"
  fi
  for _f in /opt/sbin/tailscaled /opt/bin/tailscale; do [ -f "$_f" ] && cp -p "$_f" "$_f.prev"; done
  mkdir -p /opt/sbin /opt/bin
  mv "$_d/tailscaled" /opt/sbin/tailscaled && mv "$_d/tailscale" /opt/bin/tailscale || { err "Не удалось скопировать бинарники"; return 1; }
  chmod 755 /opt/sbin/tailscaled /opt/bin/tailscale
  rm -rf "$WORK/static"
  mkdir -p "$CONF_DIR"; echo "$_ver" >"$CONF_DIR/static"
  [ -f "$INIT" ] || write_init
  detect_tailscale
  ok "Установлен tailscale $TS_VER (статическая сборка, /opt/sbin/tailscaled)"
}

write_init() {
  _tun=$1; [ -n "$_tun" ] || _tun=tailscale0
  _pre=
  [ "$LOW_RAM" = 1 ] && [ "$USE_MEMLIMIT" = 1 ] && _pre="env GOMEMLIMIT=48MiB GOGC=50"
  backup_file "$INIT"
  cat >"$INIT" <<EOF
#!/bin/sh
# Сгенерировано keenetic-tailscale $SCRIPT_VERSION
ENABLED=yes
PROCS=tailscaled
ARGS="--state=$STATE_DIR/tailscaled.state --statedir=$STATE_DIR --tun=$_tun --port=41641"
PREARGS="$_pre"
PRECMD="mkdir -p $STATE_DIR"
DESC=\$PROCS
PATH=/opt/sbin:/opt/bin:/usr/sbin:/usr/bin:/sbin:/bin

. /opt/etc/init.d/rc.func
EOF
  chmod 755 "$INIT"
}

# Привести init-скрипт к нужному режиму TUN и гарантировать хранение state на /opt
fix_init() {
  [ -f "$INIT" ] || { write_init "$TUN_MODE"; return; }
  _changed=0
  _cur_tun=$(sed -n 's/.*--tun=\([^ "'"'"']*\).*/\1/p' "$INIT" | head -n1)
  if [ "$_cur_tun" != "$TUN_MODE" ] && ! { [ -z "$_cur_tun" ] && [ "$TUN_MODE" = tailscale0 ]; }; then
    backup_file "$INIT"; _changed=1
    if [ -n "$_cur_tun" ]; then
      sed -i "s/--tun=[^ \"']*/--tun=$TUN_MODE/" "$INIT"
    else
      sed -i "s/^ARGS=\([\"']\)/ARGS=\1--tun=$TUN_MODE /" "$INIT"
    fi
    info "Режим интерфейса в $INIT: ${_cur_tun:-tailscale0} → $TUN_MODE"
  fi
  if ! $GREP -q -- '--state' "$INIT"; then
    [ "$_changed" = 1 ] || backup_file "$INIT"; _changed=1
    # Перенос состояния из ОЗУ, чтобы не потерять текущую регистрацию
    if [ -f /var/lib/tailscale/tailscaled.state ]; then
      mkdir -p "$STATE_DIR"; cp -p /var/lib/tailscale/* "$STATE_DIR"/ 2>/dev/null
      info "Состояние Tailscale перенесено из /var/lib/tailscale (ОЗУ) в $STATE_DIR"
    fi
    sed -i "s#^ARGS=\([\"']\)#ARGS=\1--state=$STATE_DIR/tailscaled.state --statedir=$STATE_DIR #" "$INIT"
    warn "В init-скрипте не было --state: состояние хранилось бы в ОЗУ и терялось после перезагрузки. Исправлено."
  fi
  if [ "$LOW_RAM" = 1 ] && [ "$USE_MEMLIMIT" = 1 ] && ! $GREP -q GOMEMLIMIT "$INIT"; then
    [ "$_changed" = 1 ] || backup_file "$INIT"; _changed=1
    if $GREP -q '^PREARGS=' "$INIT"; then
      sed -i 's/^PREARGS=.*/PREARGS="env GOMEMLIMIT=48MiB GOGC=50"/' "$INIT"
    else
      sed -i '/^PROCS=/i PREARGS="env GOMEMLIMIT=48MiB GOGC=50"' "$INIT"
    fi
    info "Добавлено ограничение памяти Go (GOMEMLIMIT=48MiB)."
  fi
  return 0
}

service_stop() {
  [ -x "$INIT" ] && "$INIT" stop >/dev/null 2>&1
  sleep 1
  pidof tailscaled >/dev/null 2>&1 && killall tailscaled 2>/dev/null
  sleep 1
}

wait_daemon() {
  _i=0
  while [ "$_i" -lt 30 ]; do
    "$TS" status --json --peers=false 2>/dev/null | $GREP -q BackendState && { tick_clear; return 0; }
    tick "Запуск tailscaled" "$_i"
    sleep 1; _i=$((_i + 1))
  done
  tick_clear
  return 1
}

# Перезапуск устойчив к обрыву SSH-сессии (если мы подключены через Tailscale)
service_restart() {
  if [ "$OVER_TS" = 1 ]; then
    nohup sh -c "'$INIT' stop; sleep 1; killall tailscaled 2>/dev/null; sleep 1; '$INIT' start" >/dev/null 2>&1 &
  else
    service_stop
    "$INIT" start >/dev/null 2>&1
  fi
  if wait_daemon; then ok "tailscaled запущен (PID $(pidof tailscaled))"; return 0; fi
  err "tailscaled не запустился. Последние строки ручного запуска:"
  _args=$(sed -n 's/^ARGS="\(.*\)"/\1/p' "$INIT" | head -n1)
  ( "$TSD" $_args >"$WORK/tsd.out" 2>&1 & _p=$!; sleep 5; kill $_p 2>/dev/null ) 2>/dev/null
  tail -n 15 "$WORK/tsd.out" 2>/dev/null | sed 's/^/    /'
  return 1
}

# ---------------------------- Регистрация ------------------------------------
show_register() {
  _url=$1; _id=${_url##*/}
  printf '\n%s┌──────────────────────────────────────────────────────────────────┐%s\n' "$C_G" "$C_0"
  printf '%s│%s Подтвердите узел на VPS (скопируйте команду целиком):\n' "$C_G" "$C_0"
  printf '%s│%s\n' "$C_G" "$C_0"
  printf '%s│%s   %ssudo headscale auth register --auth-id %s --user %s%s\n' "$C_G" "$C_0" "$C_W" "$_id" "$HS_USER" "$C_0"
  printf '%s│%s\n' "$C_G" "$C_0"
  printf '%s│%s Для старых версий Headscale:\n' "$C_G" "$C_0"
  printf '%s│%s   sudo headscale nodes register --key %s --user %s\n' "$C_G" "$C_0" "$_id" "$HS_USER"
  printf '%s│%s Ссылка: %s\n' "$C_G" "$C_0" "$_url"
  printf '%s└──────────────────────────────────────────────────────────────────┘%s\n' "$C_G" "$C_0"
  say "Жду подтверждения (до 15 минут, Ctrl+C — прервать)..."
}

up_args() {
  set -- --login-server="$HS_URL" --hostname="$TS_HOSTNAME" --accept-dns=false --accept-routes=false --reset
  [ "$TUN_MODE" != userspace-networking ] && set -- "$@" --netfilter-mode="$NF_MODE"
  [ -n "$ADV_ROUTES" ] && set -- "$@" --advertise-routes="$ADV_ROUTES"
  UP_ARGS="$*"   # значения проверены (без пробелов), поэтому безопасно хранить строкой
}

# Применить настройки к уже зарегистрированному узлу без повторной авторизации
ts_apply_prefs() {
  step "Применение настроек к существующей регистрации"
  up_args
  # shellcheck disable=SC2086
  if "$TS" up $UP_ARGS --timeout=40s >"$WORK/up.out" 2>&1; then
    detect_tailscale; ok "Настройки применены: $TS_SELF_IP ($TS_SELF_DNS)"
    case "$TS_SELF_DNS" in
      "$TS_HOSTNAME".*|"") : ;;
      *) warn "В Headscale узел называется «${TS_SELF_DNS%%.*}». Переименовать: sudo headscale nodes rename -i <ID> $TS_HOSTNAME" ;;
    esac
    return 0
  fi
  warn "tailscale up не применил настройки без повторного входа:"; sed 's/^/    /' "$WORK/up.out"
  return 1
}

ts_register() {
  step "Регистрация узла в Headscale"
  if [ "$(backend_state)" = Running ]; then
    warn "Выполняю logout текущей регистрации. После новой регистрации IP 100.x может измениться."
    "$TS" logout >/dev/null 2>&1
    _i=0; while [ "$(backend_state)" = Running ] && [ "$_i" -lt 15 ]; do sleep 1; _i=$((_i + 1)); done
  fi
  up_args
  set -- $UP_ARGS
  if [ "$AUTH_MODE" = key ]; then
    umask 077; printf '%s' "$TS_AUTHKEY" >"$WORK/authkey"; umask 022
    if ver_ge "$TS_VER" 1.60; then
      spin_run "Регистрация по pre-auth key" "$TS" up "$@" --auth-key="file:$WORK/authkey" --timeout=120s
    else
      spin_run "Регистрация по pre-auth key" "$TS" up "$@" --auth-key="$TS_AUTHKEY" --timeout=120s
    fi
    _rc=$?; rm -f "$WORK/authkey"; TS_AUTHKEY=
    [ "$_rc" = 0 ] || { err "tailscale up завершился с ошибкой (ключ просрочен/использован/не reusable?)."; return 1; }
  else
    : >"$WORK/up.out"
    "$TS" up "$@" >"$WORK/up.out" 2>&1 &
    _up=$!; _shown=0; _i=0
    while [ "$_i" -lt 900 ]; do
      [ "$(backend_state)" = Running ] && break
      if [ "$_shown" = 0 ]; then
        _url=$($GREP -o 'https://[^[:space:]]*/register/[^[:space:]]*' "$WORK/up.out" 2>/dev/null | head -n1)
        [ -n "$_url" ] || _url=$($GREP -o 'https://[^[:space:]]*' "$WORK/up.out" 2>/dev/null | head -n1)
        [ -n "$_url" ] && { tick_clear; show_register "$_url"; _shown=1; }
      fi
      if ! kill -0 "$_up" 2>/dev/null; then
        [ "$(backend_state)" = Running ] && break
        tick_clear
        err "tailscale up завершился без регистрации:"; sed 's/^/    /' "$WORK/up.out"; return 1
      fi
      if [ "$_shown" = 0 ]; then tick "Связь с Headscale, получение ссылки регистрации" "$_i"
      else tick "Ожидание подтверждения на VPS (осталось $(( (900 - _i) / 60 )) мин)" "$_i"; fi
      sleep 2; _i=$((_i + 2))
    done
    tick_clear
    kill "$_up" 2>/dev/null; wait "$_up" 2>/dev/null
    [ "$(backend_state)" = Running ] || { err "Узел не подтверждён за 15 минут."; return 1; }
  fi
  detect_tailscale
  ok "Узел зарегистрирован: $TS_SELF_IP ($TS_SELF_DNS)"
  case "$TS_SELF_DNS" in
    "$TS_HOSTNAME".*|"") : ;;
    *) warn "Headscale присвоил имя «${TS_SELF_DNS%%.*}» вместо «$TS_HOSTNAME» — вероятно, такое имя уже занято."
       warn "Переименовать на VPS: sudo headscale nodes rename -i <ID> <новое-имя> (ID: sudo headscale nodes list)" ;;
  esac
  if [ -n "$ADV_ROUTES" ]; then
    warn "Маршрут $ADV_ROUTES объявлен, но его нужно одобрить на VPS:"
    say  "    sudo headscale nodes list-routes            # узнать ID узла"
    say  "    sudo headscale nodes approve-routes -i <ID> -r $ADV_ROUTES"
    say  "    (старые версии: sudo headscale routes list / routes enable -r <ID маршрута>)"
  fi
}

# ------------------------------- Serve ---------------------------------------
serve_json() { "$TS" serve status --json 2>/dev/null; }
serve_port_used() { serve_json | $GREP -q "\"$1\""; }

add_serve() { # kind(http|tcp) ext_port target label
  _k=$1; _e=$2; _t=$3; _l=$4
  if serve_port_used "$_e"; then
    _hp=${_t#*://}
    if [ "$(serve_json | $GREP -c "$_hp")" -gt 0 ]; then
      ok "$_l: :$_e → $_t (уже настроено)"; return 0
    fi
    warn "Порт $_e уже используется в текущей конфигурации Serve:"
    "$TS" serve status 2>/dev/null | sed 's/^/    /'
    if yesno "Заменить правило для порта $_e на «$_l → $_t»?" n; then
      "$TS" serve --"$_k"="$_e" off >/dev/null 2>&1
    else
      info "Оставлено как есть: порт $_e"; return 0
    fi
  fi
  if "$TS" serve --bg --"$_k"="$_e" "$_t" >"$WORK/serve.out" 2>&1; then
    ok "$_l: :$_e → $_t"
    SERVE_DONE="$SERVE_DONE
$_k $_e $_l"
  else
    err "$_l: не удалось настроить Serve :$_e → $_t"; sed 's/^/    /' "$WORK/serve.out"
  fi
}

# Выбор сервисов. Результат — строки "kind ext host:port label" в SERVICES
choose_services() {
  step "Сервисы для удалённого доступа"
  scan_ports
  SERVICES=
  _ssh_entware=; _ssh_cli=
  if port_listening 222; then _ssh_entware=222; port_listening 22 && _ssh_cli=22
  elif port_listening 22; then _ssh_entware=22; fi

  say "    Обнаруженные порты:"
  for _p in 80 1000 22 222 9090; do
    if port_listening "$_p"; then say "      ${C_G}●${C_0} $_p  ($(port_prog "$_p"))"; else say "      ○ $_p  (не слушается)"; fi
  done

  say "    ${C_G}1) Простой — Keenetic, XKeenUI, SSH Entware и Zashboard (рекомендуется)${C_0}"
  say "    2) Ручной — выбрать отдельные сервисы и дополнительные порты"
  ask_choice _service_mode "Режим выбора сервисов" 1 "1 2"
  if [ "$_service_mode" = 1 ]; then
    _simple_ssh=${_ssh_entware:-222}
    while :; do
      ask _simple_ssh "Локальный порт SSH Entware" "$_simple_ssh"
      valid_port "$_simple_ssh" && break
      warn "Порт — число от 1 до 65535"
      { [ "$ASSUME_YES" = 1 ] || [ "$HAVE_TTY" != 1 ]; } && return 1
    done
    SERVICES="http 8081 http://$(port_target_host 80 http):80 Keenetic
http 8082 http://$(port_target_host 1000 http):1000 XKeenUI
tcp 2222 tcp://$(port_target_host "$_simple_ssh"):$_simple_ssh SSH_Entware
http 8083 http://$(port_target_host 9090 http):9090 Mihomo/Zashboard"
    for _p in 80 1000 "$_simple_ssh" 9090; do
      port_listening "$_p" || warn "Порт $_p сейчас не слушается; правило будет создано заранее."
    done
    return 0
  fi

  _svc() { # kind default_local ext label default_yesno
    _lp=$2
    if port_listening "$_lp"; then _dflt=$5; else _dflt=n; fi
    if yesno "Открыть «$4» (локальный порт $_lp → внешний $3)?" "$_dflt"; then
      while :; do
        ask _lp "  Локальный порт «$4»" "$2"
        valid_port "$_lp" && break
        warn "  Порт — число от 1 до 65535"
        { [ "$ASSUME_YES" = 1 ] || [ "$HAVE_TTY" != 1 ]; } && return
      done
      port_listening "$_lp" || warn "  На порту $_lp сейчас ничего не слушает — правило будет создано, но может не работать."
      _h=$(port_target_host "$_lp" "$1")
      if [ "$1" = http ]; then _tgt="http://$_h:$_lp"; else _tgt="tcp://$_h:$_lp"; fi
      SERVICES="$SERVICES
$1 $3 $_tgt $(echo "$4" | tr ' ' '_')"
    fi
  }
  _svc http 80   8081 "Веб-интерфейс Keenetic" y
  _svc http 1000 8082 "XKeenUI" y
  _svc tcp  "${_ssh_entware:-222}" 2222 "SSH Entware" y
  [ -n "$_ssh_cli" ] && _svc tcp "$_ssh_cli" 2223 "SSH KeeneticOS CLI" n
  _svc http 9090 8083 "Mihomo/Zashboard" y

  # Прочие слушающие сервисы — предложить выбрать
  _others=$(echo "$LISTEN_TABLE" | awk '$1!=22 && $1!=222 && $1!=80 && $1!=1000 && $1!=9090 && $1!=53 && $1!=41641 && $1<32768 {print}')
  if [ -n "$_others" ]; then
    say ""
    say "    Другие слушающие TCP-порты на роутере:"
    echo "$_others" | while read -r _p _a _g; do
      _hint=
      case "$_p" in
        3000) _hint=" — возможно AdGuard Home" ;; 9091) _hint=" — возможно Transmission" ;;
        443|8443) _hint=" — HTTPS" ;; 7681) _hint=" — возможно ttyd (веб-терминал)" ;;
        19999) _hint=" — возможно Netdata" ;; 5000|8080|8090) _hint=" — веб-панель?" ;;
        139|445) _hint=" — SMB (не рекомендуется публиковать)" ;;
      esac
      say "      $_p  $_a  $_g$_hint"
    done
    ask _extra "  Дополнительные порты через запятую в виде порт:http или порт:tcp (Enter — пропустить)" "-"
    if [ "$_extra" != "-" ]; then
      _nh=8084; _nt=2224
      for _item in $(echo "$_extra" | tr ',' ' '); do
        _p=${_item%%:*}; _k=${_item#*:}; [ "$_k" = "$_item" ] && _k=http
        valid_port "$_p" || { warn "Пропускаю «$_item»"; continue; }
        _h=$(port_target_host "$_p" "$_k")
        if [ "$_k" = tcp ]; then SERVICES="$SERVICES
tcp $_nt tcp://$_h:$_p port_$_p"; _nt=$((_nt + 1))
        else SERVICES="$SERVICES
http $_nh http://$_h:$_p port_$_p"; _nh=$((_nh + 1)); fi
      done
    fi
  fi
  SERVICES=$(echo "$SERVICES" | sed '/^$/d')
}

apply_services() {
  step "Настройка Tailscale Serve"
  ver_ge "$TS_VER" 1.52 || { err "Tailscale $TS_VER слишком старый для «serve --bg» (нужен ≥ 1.52). Выполните: $SELF update"; return 1; }
  if [ -n "$(serve_json | sed 's/[{} \n]//g')" ]; then
    info "Текущая конфигурация Serve:"; "$TS" serve status 2>/dev/null | sed 's/^/    /'
  fi
  SERVE_DONE=
  printf '%s\n' "$SERVICES" >"$WORK/services.lst"
  # Цикл с перенаправлением файла (не через pipe), чтобы вопросы читались из /dev/tty в текущей оболочке
  while read -r _k _e _t _l; do
    [ -n "$_k" ] || continue
    add_serve "$_k" "$_e" "$_t" "$(echo "$_l" | tr '_' ' ')"
  done <"$WORK/services.lst"
  rm -f "$WORK/services.lst"
}

# Keep ownership per exact Serve port and target. The helper updates one rule
# at a time and records progress only after a successful change.
write_lan_helper() {
  cat >"$LAN_HELPER" <<'LAN_HELPER_EOF'
#!/bin/sh
PATH=/opt/sbin:/opt/bin:/usr/bin:/usr/sbin:/bin:/sbin
export PATH
rules=/opt/etc/keenetic-tailscale/lan-serve-rules
log=/opt/var/log/keenetic-tailscale-lan-refresh.log
lock=/tmp/keenetic-tailscale-lan-refresh.lock
# Лог пишется только при изменении сообщений и ограничен ~64 КБ: задача
# запускается каждую минуту, а /opt часто на внутренней флеш-памяти.
msgs=
note() { msgs="$msgs$*
"; }
flush() {
  [ -n "$msgs" ] || { rm -f "$log.last"; return 0; }
  [ "$msgs" = "$(cat "$log.last" 2>/dev/null)
" ] && return 0
  printf '%s' "$msgs" >"$log.last"
  printf '%s' "$msgs" | while IFS= read -r m; do
    [ -n "$m" ] && printf '%s %s\n' "$(date '+%Y-%m-%d %H:%M:%S')" "$m"
  done >>"$log"
  if [ "$(wc -c <"$log" 2>/dev/null || echo 0)" -gt 65536 ]; then
    tail -n 200 "$log" >"$log.tmp" && mv "$log.tmp" "$log"
  fi
}
ts=$(command -v tailscale)
[ -n "$ts" ] || exit 1
[ -s "$rules" ] || { note "missing or empty rules: $rules"; flush; exit 1; }
if ! mkdir "$lock" 2>/dev/null; then
  owner=$(cat "$lock/pid" 2>/dev/null)
  [ -n "$owner" ] && kill -0 "$owner" 2>/dev/null && exit 0
  # Пустой или устаревший lock (прерванный запуск) — снимаем
  rm -f "$lock/pid"
  rmdir "$lock" 2>/dev/null || exit 0
  mkdir "$lock" 2>/dev/null || exit 0
fi
trap 'rm -f "$lock/pid"; rmdir "$lock" 2>/dev/null' EXIT
trap 'exit 1' HUP INT TERM
echo $$ >"$lock/pid"
new=$(ip -4 addr show dev br0 2>/dev/null | awk '$1=="inet"{split($2,a,"/");print a[1];exit}')
[ -n "$new" ] || exit 0
while read -r kind ext localport old; do
  [ -n "$kind" ] || continue
  [ "$old" != "$new" ] || continue
  json=$("$ts" serve status --json 2>/dev/null) || { note "tailscale serve status failed"; break; }
  if [ "$kind" = http ]; then
    target=$(printf '%s' "$json" | /opt/bin/jq -er --arg p ":$ext" '[.Web // {} | to_entries[] | select(.key | endswith($p)) | .value.Handlers["/"].Proxy] | if length == 1 and .[0] != null then .[0] else error("mapping") end' 2>/dev/null) || { note "missing or ambiguous http :$ext"; continue; }
    case "$target" in "http://$old:$localport"|"http://$old:$localport/") ;; "http://$new:$localport"|"http://$new:$localport/") old=$new ;; *) note "conflict http :$ext ($target)"; continue ;; esac
    if [ "$old" != "$new" ]; then
      out=$("$ts" serve --bg --http="$ext" "http://$new:$localport" 2>&1) || { note "serve http :$ext failed: $out"; continue; }
      note "http :$ext $old -> $new"
    fi
  else
    target=$(printf '%s' "$json" | /opt/bin/jq -er --arg p "$ext" '.TCP[$p].TCPForward' 2>/dev/null) || { note "missing tcp :$ext"; continue; }
    case "$target" in "$old:$localport") ;; "$new:$localport") old=$new ;; *) note "conflict tcp :$ext ($target)"; continue ;; esac
    if [ "$old" != "$new" ]; then
      out=$("$ts" serve --bg --tcp="$ext" "tcp://$new:$localport" 2>&1) || { note "serve tcp :$ext failed: $out"; continue; }
      note "tcp :$ext $old -> $new"
    fi
  fi
  awk -v k="$kind" -v e="$ext" -v n="$new" 'BEGIN{OFS=" "} $1==k && $2==e {$4=n} {print}' "$rules" >"$rules.tmp" && mv "$rules.tmp" "$rules"
done <"$rules"
flush
exit 0
LAN_HELPER_EOF
  chmod 755 "$LAN_HELPER"
}

# Select the spool of the running Entware daemon; never assume /opt/etc/crontab
# is consumed by BusyBox crond.
lan_crontab() {
  case "$LAN_CRON" in
    busybox) /opt/bin/busybox crontab -c /opt/var/spool/cron/crontabs "$@" ;;
    vixie) /opt/bin/crontab "$@" ;;
    *) return 1 ;;
  esac
}
detect_lan_cron() {
  LAN_CRON=; _busy_pid=; _vixie_exe=
  for _pid in $(pidof crond cron 2>/dev/null); do
    _exe=$(readlink "/proc/$_pid/exe" 2>/dev/null)
    case "$_exe" in
      /opt/bin/busybox) [ -z "$_busy_pid" ] || return 1; _busy_pid=$_pid ;;
      /opt/sbin/cron|/opt/sbin/cron-vixie|/opt/sbin/crond|/opt/sbin/crond-cronie) [ -z "$_vixie_exe" ] || return 1; _vixie_exe=$_exe ;;
    esac
  done
  if [ -n "$_busy_pid" ] && [ -n "$_vixie_exe" ]; then
    # Both daemons must use the Entware default spool. Refuse a custom
    # BusyBox -c directory or unconfirmed Vixie paths.
    _args=$(tr '\000' ' ' <"/proc/$_busy_pid/cmdline" 2>/dev/null) || return 1
    case " $_args " in *' -c'*) return 1 ;; esac
    command -v strings >/dev/null 2>&1 || return 1
    strings "$_vixie_exe" 2>/dev/null | $GREP -Fxq /opt/var/spool/cron/crontabs || return 1
    strings /opt/bin/crontab-vixie 2>/dev/null | $GREP -Fxq /opt/var/spool/cron/crontabs || return 1
    _busy_table=$(/opt/bin/busybox crontab -c /opt/var/spool/cron/crontabs -l 2>/dev/null) || return 1
    _vixie_table=$(/opt/bin/crontab -l 2>/dev/null) || return 1
    [ "$_busy_table" = "$_vixie_table" ] || return 1
    LAN_CRON=busybox
    warn "Работают два cron с общим расписанием; задача защищена блокировкой."
  elif [ -n "$_busy_pid" ]; then LAN_CRON=busybox
  elif [ -n "$_vixie_exe" ]; then LAN_CRON=vixie
  fi
  [ -n "$LAN_CRON" ]
}

configure_lan_refresh() (
  [ -n "$SERVICES" ] || return 0
  ensure_jq || { warn "Автообновление LAN не настроено: jq недоступен."; return 0; }
  if ! detect_lan_cron; then
    if pidof crond cron >/dev/null 2>&1; then
      warn "Не удалось однозначно определить работающий cron; автообновление LAN не включено."
      return 0
    fi
    ensure_cron && detect_lan_cron ||
      { warn "Нет работающего cron; автообновление LAN не включено. Повторите: $SELF lan-refresh"; return 0; }
  fi
  _lock=/tmp/keenetic-tailscale-lan-refresh.lock
  _try=0
  until mkdir "$_lock" 2>/dev/null; do
    # Lock держит минутная задача (доли секунды) или он остался от прерванного запуска
    _owner=$(cat "$_lock/pid" 2>/dev/null)
    if [ "$_try" -ge 3 ] && ! { [ -n "$_owner" ] && kill -0 "$_owner" 2>/dev/null; }; then
      rm -f "$_lock/pid"; rmdir "$_lock" 2>/dev/null
    fi
    _try=$((_try + 1))
    [ "$_try" -le 10 ] || { warn "Обновление LAN уже выполняется; повторите настройку Serve."; return 0; }
    sleep 1
  done
  echo $$ >"$_lock/pid"
  trap 'rm -f "$_lock/pid"; rmdir "$_lock" 2>/dev/null' EXIT
  _json=$(serve_json) || { warn "Не удалось прочитать Serve."; return 0; }
  _legacy=0
  if [ -f /opt/bin/serve-lan-refresh.sh ] &&
     [ -f /opt/var/lib/serve-lan-refresh/last-ip ] &&
     $GREP -q 'Update the four known Tailscale Serve destinations' /opt/bin/serve-lan-refresh.sh &&
     lan_crontab -l 2>/dev/null | $GREP -Fxq '* * * * * /bin/sh /opt/bin/serve-lan-refresh.sh >> /tmp/serve-lan-refresh.log 2>&1'; then
    _legacy=1
  fi
  : >"$WORK/lan-rules"
  [ -f "$LAN_RULES" ] && cat "$LAN_RULES" >"$WORK/lan-rules"
  printf '%s\n' "$SERVICES" >"$WORK/lan-services"
  while read -r _rk _re _rt _rl; do
    [ -n "$_rk" ] || continue
    _rh=${_rt#*://}; _rp=${_rh##*:}; _rh=${_rh%:*}
    [ "$_rh" = "$LAN_IP" ] || continue
    # Only explicitly selected rules whose live target exactly matches are tracked.
    # This also restores tracking when its rules file is missing.
    if [ "$_rk" = http ]; then
      _actual=$(printf '%s' "$_json" | /opt/bin/jq -er --arg p ":$_re" '[.Web // {} | to_entries[] | select(.key | endswith($p)) | .value.Handlers["/"].Proxy] | if length == 1 and .[0] != null then .[0] else error("mapping") end' 2>/dev/null) || continue
      [ "$_actual" = "http://$_rh:$_rp" ] || continue
    else
      _actual=$(printf '%s' "$_json" | /opt/bin/jq -er --arg p "$_re" '.TCP[$p].TCPForward' 2>/dev/null) || continue
      [ "$_actual" = "$_rh:$_rp" ] || continue
    fi
    awk -v k="$_rk" -v e="$_re" '!($1==k && $2==e)' "$WORK/lan-rules" >"$WORK/lan-rules.tmp"
    mv "$WORK/lan-rules.tmp" "$WORK/lan-rules"
    printf '%s %s %s %s\n' "$_rk" "$_re" "$_rp" "$_rh" >>"$WORK/lan-rules"
  done <"$WORK/lan-services"
  [ -s "$WORK/lan-rules" ] || { warn "Нет подходящих правил Serve для отслеживания LAN."; return 0; }
  if [ "$_legacy" = 1 ]; then
    for _entry in 'http 8081 80' 'http 8082 1000' 'http 8083 9090' 'tcp 2222 22'; do
      if ! awk -v entry="$_entry" -v ip="$LAN_IP" '($1" "$2" "$3)==entry && $4==ip{found=1} END{exit !found}' "$WORK/lan-rules"; then
        warn "Тестовый механизм оставлен: для перехода выберите все четыре существующих правила."
        return 0
      fi
    done
  fi
  write_lan_helper
  cp "$WORK/lan-rules" "$LAN_RULES"
  chmod 600 "$LAN_RULES"
  _legacy_line=
  [ "$_legacy" = 1 ] && _legacy_line='* * * * * /bin/sh /opt/bin/serve-lan-refresh.sh >> /tmp/serve-lan-refresh.log 2>&1'
  cron_set_marked "* * * * * /bin/sh $LAN_HELPER $LAN_CRON_MARK" "$LAN_CRON_MARK" "$_legacy_line" ||
    { warn "Не удалось установить cron для обновления LAN."; return 0; }
  ok "Обновление LAN-адресов Serve включено раз в минуту."
)

# Записать в crontab root строку с меткой (старая строка с той же меткой заменяется).
# $3 — необязательная строка, которую нужно удалить (устаревший механизм).
cron_set_marked() {
  _cline=$1; _cmark=$2; _cdrop=$3
  if ! lan_crontab -l >"$WORK/lan-crontab" 2>"$WORK/lan-crontab.err"; then
    # Продолжаем, только если планировщик явно сообщает об отсутствии crontab.
    if [ "$LAN_CRON" = busybox ] && [ ! -e /opt/var/spool/cron/crontabs/root ]; then
      : >"$WORK/lan-crontab"
    elif [ "$LAN_CRON" = vixie ] && LC_ALL=C $GREP -qi 'no crontab for' "$WORK/lan-crontab.err"; then
      : >"$WORK/lan-crontab"
    else
      warn "Не удалось прочитать расписание root; задания cron не менялись."
      return 1
    fi
  fi
  awk -v mark="$_cmark" -v drop="$_cdrop" '
    index($0, mark) {next}
    drop != "" && $0 == drop {next}
    {print}
  ' "$WORK/lan-crontab" >"$WORK/lan-crontab.new"
  printf '%s\n' "$_cline" >>"$WORK/lan-crontab.new"
  lan_crontab "$WORK/lan-crontab.new"
}

# Удалить из всех известных расписаний строки с меткой — без определения
# работающего cron, чтобы удаление срабатывало, даже если cron остановлен.
cron_remove_marked() {
  _cmark=$1
  if [ -e "/opt/var/spool/cron/crontabs/root" ] && $GREP -qF "$_cmark" /opt/var/spool/cron/crontabs/root 2>/dev/null; then
    if [ -x /opt/bin/busybox ] && /opt/bin/busybox crontab -c /opt/var/spool/cron/crontabs -l >"$WORK/rm-cron" 2>/dev/null; then
      $GREP -vF "$_cmark" "$WORK/rm-cron" >"$WORK/rm-cron.new"
      /opt/bin/busybox crontab -c /opt/var/spool/cron/crontabs "$WORK/rm-cron.new" 2>/dev/null
    fi
    $GREP -qF "$_cmark" /opt/var/spool/cron/crontabs/root 2>/dev/null &&
      sed -i "\\#$_cmark#d" /opt/var/spool/cron/crontabs/root
  fi
  if [ -x /opt/bin/crontab ] && /opt/bin/crontab -l 2>/dev/null | $GREP -qF "$_cmark"; then
    /opt/bin/crontab -l 2>/dev/null | $GREP -vF "$_cmark" >"$WORK/rm-cron.new"
    /opt/bin/crontab "$WORK/rm-cron.new" 2>/dev/null
  fi
  [ -f /opt/etc/crontab ] && $GREP -qF "$_cmark" /opt/etc/crontab && sed -i "\\#$_cmark#d" /opt/etc/crontab
  return 0
}

ensure_jq() {
  [ -x /opt/bin/jq ] && return 0
  # Список пакетов может быть не загружен (режимы serve/lan-refresh не делают opkg update)
  spin_run "Установка jq" opkg_try install jq ||
    { spin_run "Обновление списка пакетов Entware" opkg update; spin_run "Установка jq" opkg_try install jq; }
  [ -x /opt/bin/jq ]
}

# Если cron не запущен вовсе — запустить имеющийся или установить пакет cron.
ensure_cron() {
  pidof crond cron >/dev/null 2>&1 && return 0
  _ci=
  for _c in /opt/etc/init.d/S*cron*; do [ -x "$_c" ] && { _ci=$_c; break; }; done
  if [ -z "$_ci" ] && [ -x /opt/sbin/crond ] && [ "$(readlink -f /opt/sbin/crond 2>/dev/null)" = /opt/bin/busybox ] &&
     /opt/bin/busybox --list 2>/dev/null | $GREP -qx crond; then
    # В Entware уже есть BusyBox crond (/opt/sbin/crond -> busybox), но он не запускается.
    # Создаём для него автозапуск вместо установки отдельного пакета.
    _ci=/opt/etc/init.d/S10crond
    cat >"$_ci" <<'CRON_EOF'
#!/bin/sh
# kts-crond: BusyBox crond, автозапуск создан установщиком remote-access-to-routers
ENABLED=yes
PROCS=crond
ARGS="-c /opt/var/spool/cron/crontabs"
PREARGS=""
PRECMD="mkdir -p /opt/var/spool/cron/crontabs"
DESC=$PROCS
PATH=/opt/sbin:/opt/bin:/usr/sbin:/usr/bin:/sbin:/bin

. /opt/etc/init.d/rc.func
CRON_EOF
    chmod 755 "$_ci"
    info "Создан автозапуск BusyBox crond: $_ci"
  fi
  if [ -z "$_ci" ]; then
    spin_run "Установка планировщика cron из Entware" opkg_try install cron || return 1
    for _c in /opt/etc/init.d/S*cron*; do [ -x "$_c" ] && { _ci=$_c; break; }; done
  fi
  [ -n "$_ci" ] || { warn "После установки cron не найден init-скрипт /opt/etc/init.d/S*cron*."; return 1; }
  "$_ci" start >/dev/null 2>&1
  sleep 2
  pidof crond cron >/dev/null 2>&1 && { ok "Планировщик cron запущен ($_ci)"; return 0; }
  warn "cron не запустился ($_ci start)."
  return 1
}

# ------------------------------ Прочее ---------------------------------------
install_watchdog() {
  cat >"$WATCHDOG" <<EOF
#!/bin/sh
# keenetic-tailscale watchdog: поднимает tailscaled, если процесс завершился
pidof tailscaled >/dev/null 2>&1 || $INIT start >/dev/null 2>&1
EOF
  chmod 755 "$WATCHDOG"
  # Тот же планировщик, что и для обновления LAN: /opt/etc/crontab и cron.5mins
  # читаются не каждым cron (BusyBox crond берёт задания из spool).
  ensure_cron
  if detect_lan_cron && cron_set_marked "*/5 * * * * /bin/sh $WATCHDOG # keenetic-tailscale-watchdog" "# keenetic-tailscale-watchdog"; then
    rm -f /opt/etc/cron.5mins/keenetic-tailscale-watchdog
    [ -f /opt/etc/crontab ] && sed -i '/keenetic-tailscale-watchdog/d' /opt/etc/crontab
  elif [ -d /opt/etc/cron.5mins ]; then
    ln -sf "$WATCHDOG" /opt/etc/cron.5mins/keenetic-tailscale-watchdog
  elif [ -f /opt/etc/crontab ]; then
    $GREP -q keenetic-tailscale-watchdog /opt/etc/crontab || echo "*/5 * * * * root $WATCHDOG" >>/opt/etc/crontab
  else
    warn "cron недоступен — watchdog создан, но не подключён."; return 0
  fi
  ok "Watchdog: проверка каждые 5 минут ($WATCHDOG)"
}

create_swap() {
  if [ "$OPT_INTERNAL" = 1 ]; then warn "Entware во внутренней флеш-памяти — swap туда создавать не буду (износ, мало места)."; return 0; fi
  if [ "${SWAP_TOTAL_KB:-0}" -gt 0 ]; then info "Swap уже есть."; return 0; fi
  have mkswap && have swapon || spin_run "Установка swap-utils" opkg_try install swap-utils
  have mkswap && have swapon || { warn "Нет mkswap/swapon — swap не создан."; return 0; }
  ask _swmb "Размер swap-файла, МБ" 256
  [ "$(( _swmb * 1024 + 20480 ))" -lt "$OPT_AVAIL_KB" ] || { warn "Не хватит места на /opt для swap."; return 0; }
  SPIN_FILE=/opt/swapfile; SPIN_TOTAL=$(( _swmb * 1048576 ))
  spin_run "Создание swap-файла ${_swmb} МБ" dd if=/dev/zero of=/opt/swapfile bs=1048576 count="$_swmb" && chmod 600 /opt/swapfile &&
    mkswap /opt/swapfile >/dev/null 2>&1 && swapon /opt/swapfile 2>/dev/null || {
      warn "Ядро не приняло swap — файл удалён."; swapoff /opt/swapfile 2>/dev/null; rm -f /opt/swapfile; return 0; }
  cat >/opt/etc/init.d/S01swap <<'EOF'
#!/bin/sh
case "$1" in
  start) [ -f /opt/swapfile ] && swapon /opt/swapfile 2>/dev/null ;;
  stop)  swapoff /opt/swapfile 2>/dev/null ;;
esac
EOF
  chmod 755 /opt/etc/init.d/S01swap
  ok "Swap ${_swmb} МБ включён и будет подключаться при старте Entware"
}

save_config() {
  mkdir -p "$CONF_DIR"
  {
    echo "# keenetic-tailscale $SCRIPT_VERSION — без секретов"
    echo "SAVED_HS_URL='$HS_URL'"; echo "SAVED_HS_USER='$HS_USER'"; echo "SAVED_TS_DOMAIN='$TS_DOMAIN'"
    echo "SAVED_STATE_DIR='$STATE_DIR'"
    echo "SAVED_HOSTNAME='$TS_HOSTNAME'"; echo "SAVED_LAN_IP='$LAN_IP'"
    echo "SAVED_TUN_MODE='$TUN_MODE'"; echo "SAVED_NF_MODE='$NF_MODE'"
    echo "SAVED_ADV_ROUTES='$ADV_ROUTES'"
    echo "SAVED_SERVICES='$SERVICES'"
  } >"$CONF_FILE"
  chmod 600 "$CONF_FILE"
}

load_config() {
  if [ -f "$CONF_FILE" ]; then
    # shellcheck disable=SC1090
    . "$CONF_FILE"
  fi
  # Явно заданные переменные окружения важнее сохранённых значений
  HS_URL=${ENV_HS_URL:-${SAVED_HS_URL:-$DEFAULT_HS_URL}}
  HS_USER=${ENV_HS_USER:-${SAVED_HS_USER:-$DEFAULT_HS_USER}}
  TS_DOMAIN=${ENV_TS_DOMAIN:-${SAVED_TS_DOMAIN:-$DEFAULT_TS_DOMAIN}}
  # Если уже есть init-скрипт со своим --statedir — используем его, чтобы не потерять регистрацию
  _sd=
  [ -f "$INIT" ] && _sd=$(sed -n 's/.*--statedir=\([^ "'"'"']*\).*/\1/p' "$INIT" | head -n1)
  case "$_sd" in /opt/*) STATE_DIR=$_sd ;; *) [ -n "$SAVED_STATE_DIR" ] && STATE_DIR=$SAVED_STATE_DIR ;; esac
  return 0
}

print_summary() {
  detect_tailscale
  _dns=${TS_SELF_DNS:-$TS_HOSTNAME.$TS_DOMAIN}
  _ip=${TS_SELF_IP:-<IP>}

  # ---- Финальные проверки ----
  step "Финальная проверка"
  CHECK_FAIL=0
  if [ "$(backend_state)" = Running ]; then ok "Tailscale подключён к Headscale ($TS_SELF_IP)"
  else err "Tailscale не в состоянии Running (${TS_STATE:-?})"; CHECK_FAIL=1; fi
  scan_ports
  _sj=$(serve_json)
  : >"$WORK/links.lst"
  printf '%s\n' "$SERVICES" >"$WORK/services.lst"
  while read -r _k _e _t _l; do
    [ -n "$_k" ] || continue
    _l=$(echo "$_l" | tr '_' ' ')
    _tp=${_t##*:}; _st=ok; _why=
    echo "$_sj" | $GREP -q "\"$_e\"" || { _st=fail; _why="нет правила Serve :$_e"; }
    if [ "$_st" = ok ]; then
      if [ "$_k" = http ]; then
        _code=$(http_code "$_t/")
        [ "$_code" != 000 ] && [ -n "$_code" ] || { _st=fail; _why="сервис $_t не отвечает"; }
      else
        port_listening "$_tp" || { _st=fail; _why="на порту $_tp ничего не слушает"; }
      fi
    fi
    if [ "$_st" = ok ]; then ok "$_l: :$_e → $_t"
    else err "$_l: $_why"; CHECK_FAIL=1; fi
    case "$_k" in
      http) _sfx=/; [ "$_l" = "Mihomo/Zashboard" ] && _sfx=/ui
            _link="http://$_dns:$_e$_sfx" ;;
      tcp)  case "$_l" in SSH*) _link="ssh root@$_ip -p $_e" ;; *) _link="$_ip:$_e" ;; esac ;;
    esac
    printf '%s|%s|%s\n' "$_st" "$_l" "$_link" >>"$WORK/links.lst"
  done <"$WORK/services.lst"
  rm -f "$WORK/services.lst"

  # ---- Сводка ----
  step "Итог"
  {
    echo "Узел:         $_dns"
    echo "Tailscale IP: $_ip"
    echo "LAN IP:       $LAN_IP"
    echo "Tailscale:    $TS_VER ($TS_SOURCE), интерфейс: $TUN_MODE, netfilter: $NF_MODE"
    echo ""
    echo "Проверка с Windows (PowerShell):"
    echo "  tailscale ping $_ip"
    echo "$SERVICES" | awk -v ip="$_ip" 'NF{print "  Test-NetConnection " ip " -Port " $2}'
    echo ""
    echo "Примечания:"
    echo "  - HTTP через Serve открывайте по ИМЕНИ узла: по IP Serve может вернуть 404."
    $GREP -q 'Zashboard' "$WORK/links.lst" &&
    echo "  - Zashboard: HTTP, хост $_dns, порт 8083, путь пустой, пароль = secret Mihomo."
    echo "  - Скрипт не проверял доступ из другой сети и работу после перезагрузки."
    echo "  - Эта сводка сохранена в $SUMMARY_FILE (показать снова: cat $SUMMARY_FILE)"
    echo ""
    printf '%s\n' "================================================================"
    if [ "$CHECK_FAIL" = 0 ]; then echo "  ГОТОВО. Все проверки пройдены. Ссылки на ресурсы:"
    else echo "  ГОТОВО С ОШИБКАМИ (помечены [!!]). Ссылки на ресурсы:"; fi
    printf '%s\n' "================================================================"
    while IFS='|' read -r _st _l _link; do
      if [ "$_st" = ok ]; then _m='[OK]'; else _m='[!!]'; fi
      printf '  %s %s\n         %s\n' "$_m" "$_l" "$_link"
    done <"$WORK/links.lst"
    printf '%s\n' "================================================================"
  } | tee "$SUMMARY_FILE"
  rm -f "$WORK/links.lst"
}

# ------------------------------- Режимы --------------------------------------
cmd_status() {
  detect_tailscale
  step "Состояние"
  say "    Бинарник: ${TS:-нет} ${TS_VER:+($TS_VER, $TS_SOURCE)}"
  say "    Демон:    ${TSD_PIDS:-не запущен}   init: ${TS_INITS:-нет}"
  say "    Состояние: ${TS_STATE:-?}  IP: ${TS_SELF_IP:--}  имя: ${TS_SELF_DNS:--}"
  say "    Сервер:   ${TS_CONTROL:--}"
  [ -n "$TS" ] && [ "$TSD_COUNT" -gt 0 ] && { say "    Serve:"; "$TS" serve status 2>&1 | sed 's/^/      /'; }
  lan_refresh_status
}

cmd_doctor() {
  step "Диагностика (без секретов)"
  detect_platform; detect_arch; detect_resources; detect_lan; detect_proxy_stack; scan_ports
  say "    Модель: ${DEVICE:-?} ${MODEL:+($MODEL)} ${HW_ID:+[$HW_ID]}  KeeneticOS: ${RELEASE:-?}"
  say "    uname -m: $UNAME_M   Entware: ${ENTWARE_ARCH:-?}   Tailscale arch: ${TS_GOARCH:-?}   endian: $ENDIAN"
  say "    /opt: ${OPT_DEV:-?} (${OPT_FSTYPE:-?}), свободно $(kb_to_mb "$OPT_AVAIL_KB") из $(kb_to_mb "$OPT_TOTAL_KB") МБ;  /tmp свободно $(kb_to_mb "$TMP_AVAIL_KB") МБ"
  say "    ОЗУ: $(kb_to_mb "$MEM_TOTAL_KB") МБ, доступно $(kb_to_mb "$MEM_AVAIL_KB") МБ, swap $(kb_to_mb "${SWAP_TOTAL_KB:-0}") МБ"
  say "    /dev/net/tun: $([ "$HAS_TUN" = 1 ] && echo есть || echo НЕТ)   LAN: ${LAN_IP:-?} (${LAN_CIDR:-?})"
  [ -n "$WAN_CGNAT" ] && say "    CGNAT провайдера: $WAN_CGNAT"
  [ -n "$PROXY_STACK" ] && say "    Прокси: $PROXY_STACK"
  say "    Слушающие порты:"; echo "$LISTEN_TABLE" | sed 's/^/      /'
  [ -x /opt/etc/init.d/rc.unslung ] && say "    Автозапуск Entware: rc.unslung найден" || say "    Автозапуск Entware: rc.unslung НЕ найден"
  cmd_status
  if [ -n "$TS" ] && [ "$TSD_COUNT" -gt 0 ]; then
    say "    netcheck:"; "$TS" netcheck 2>&1 | head -n 25 | sed 's/^/      /'
  fi
  [ -f "$INIT" ] && { say "    $INIT:"; sed 's/^/      /' "$INIT"; }
}

cmd_update() {
  detect_tailscale; detect_arch; detect_resources
  [ -n "$TS" ] || die "Tailscale не установлен."
  step "Обновление Tailscale (сейчас $TS_VER, источник $TS_SOURCE)"
  case "$TS_SOURCE" in
    opkg)
      spin_run "Обновление списка пакетов Entware" opkg update
      spin_run "Обновление пакета tailscale" opkg_try upgrade tailscale ;;
    static|foreign)
      _new=$(static_latest_version)
      [ -n "$_new" ] || die "Не удалось узнать последнюю версию."
      ver_ge "$TS_VER" "$_new" && { ok "Уже последняя версия ($TS_VER)"; return 0; }
      install_static || die "Обновление не выполнено."
      ;;
  esac
  service_restart || {
    if [ -f /opt/sbin/tailscaled.prev ]; then
      warn "Откат на предыдущую версию"; mv /opt/sbin/tailscaled.prev /opt/sbin/tailscaled; mv /opt/bin/tailscale.prev /opt/bin/tailscale
      service_restart
    fi
  }
  detect_tailscale; ok "Версия: $TS_VER"
}

cmd_uninstall() {
  detect_tailscale; load_config
  step "Полное удаление Tailscale из Entware"
  # Собираем всё, что относится к Tailscale
  _bins=; for _f in /opt/bin/tailscale /opt/bin/tailscaled /opt/sbin/tailscale /opt/sbin/tailscaled \
                   /opt/bin/tailscale.prev /opt/sbin/tailscaled.prev /opt/bin/tailscaled.prev; do
    [ -e "$_f" ] && _bins="$_bins $_f"; done
  _inits=$($GREP -l 'tailscale' /opt/etc/init.d/S* 2>/dev/null | tr '\n' ' ')
  _hooks=$(ls -d /opt/etc/ndm/*/*tailscale* 2>/dev/null | tr '\n' ' ')
  _dirs=; for _d in "$STATE_DIR" /opt/var/lib/tailscale /var/lib/tailscale /opt/var/run/tailscale \
                   /var/run/tailscale /opt/var/cache/tailscale /opt/var/log/tailscale "$CONF_DIR"; do
    [ -e "$_d" ] && case " $_dirs " in *" $_d "*) ;; *) _dirs="$_dirs $_d" ;; esac; done
  _pkg=$(opkg status tailscale 2>/dev/null | sed -n 's/^Version: //p')
  _opkgtun=0
  have ndmc && ndmc -c "show interface OpkgTun0" 2>/dev/null | $GREP -q 'id: OpkgTun0' && _opkgtun=1
  _swap=0; [ -f /opt/etc/init.d/S01swap ] && $GREP -q '/opt/swapfile' /opt/etc/init.d/S01swap && _swap=1

  say "    Будет удалено:"
  [ -n "$_pkg" ]   && say "      пакет opkg:     tailscale $_pkg"
  [ -n "$_bins" ]  && say "      бинарники:     $_bins"
  [ -n "$_inits" ] && say "      автозапуск:     $_inits"
  [ -n "$_hooks" ] && say "      хуки KeeneticOS: $_hooks"
  [ -n "$_dirs" ]  && say "      данные/настройки:$_dirs"
  [ -n "$TSD_PIDS" ] && say "      процессы:       tailscaled ($TSD_PIDS), интерфейс tailscale0, правила Serve"
  say "      watchdog, автообновление LAN-адреса и их задачи cron, лог $LOG"
  [ "$_opkgtun" = 1 ] && say "      (по вопросу) интерфейс OpkgTun0 в KeeneticOS"
  [ "$_swap" = 1 ]    && say "      (по вопросу) swap-файл /opt/swapfile"
  _sdirs=$(echo "$_dirs" | tr ' ' '\n' | $GREP -v "^$CONF_DIR\$" | tr '\n' ' ' | tr -d ' ')
  if [ -z "$_pkg$_bins$_inits$_sdirs$TSD_PIDS" ] && [ ! -e "$LAN_HELPER" ]; then
    rm -rf "$CONF_DIR"; ok "Tailscale не найден — удалять нечего."; return 0
  fi
  [ "$OVER_TS" = 1 ] && warn "Вы подключены через Tailscale: SSH-сессия оборвётся, но удаление завершится в фоне (лог: $LOG)."
  if [ "$UNINSTALL_CONFIRM" != 1 ]; then
    yesno "Полностью удалить Tailscale? Удалённый доступ через Headscale к этому роутеру пропадёт" n || { info "Отменено."; return 0; }
  fi
  _rm_opkgtun=0; [ "$_opkgtun" = 1 ] && yesno "Удалить интерфейс OpkgTun0 из конфигурации KeeneticOS?" y && _rm_opkgtun=1
  _rm_swap=0;    [ "$_swap" = 1 ]    && yesno "Удалить swap-файл /opt/swapfile, созданный этим скриптом?" y && _rm_swap=1

  if [ -n "$TS" ] && [ -n "$TSD_PIDS" ]; then
    "$TS" serve reset >/dev/null 2>&1 && ok "Правила Serve сброшены"
    spin_run "Выход из Headscale (logout)" "$TS" logout
  fi
  spin_run "Остановка tailscaled" service_stop
  [ -n "$TSD" ] && "$TSD" --cleanup >/dev/null 2>&1   # убирает маршруты/правила iptables, если они были
  ip link delete tailscale0 >/dev/null 2>&1
  if [ -n "$_pkg" ]; then
    spin_run "Удаление пакета tailscale (opkg)" opkg remove tailscale ||
      spin_run "Принудительное удаление пакета tailscale" opkg remove --force-depends tailscale
  fi
  [ -n "$_bins" ]  && rm -f $_bins
  [ -n "$_inits" ] && rm -f $_inits
  [ -n "$_hooks" ] && rm -rf $_hooks
  rm -f "$WATCHDOG" /opt/etc/cron.5mins/keenetic-tailscale-watchdog
  # Задачи cron удаляем по меткам из всех расписаний, даже если cron сейчас не запущен:
  # иначе осталась бы минутная задача, вызывающая удалённый скрипт.
  cron_remove_marked "$LAN_CRON_MARK"
  cron_remove_marked "# keenetic-tailscale-watchdog"
  if [ -f /opt/etc/init.d/S10crond ] && $GREP -q '^# kts-crond' /opt/etc/init.d/S10crond &&
     ! $GREP -Evq '^[[:space:]]*(#|$)' /opt/var/spool/cron/crontabs/root 2>/dev/null; then
    /opt/etc/init.d/S10crond stop >/dev/null 2>&1
    rm -f /opt/etc/init.d/S10crond
    info "Автозапуск crond, созданный установщиком, удалён (других заданий cron нет)."
  fi
  rm -f "$LAN_HELPER" /opt/var/log/keenetic-tailscale-lan-refresh.log /opt/var/log/keenetic-tailscale-lan-refresh.log.last
  rm -rf /tmp/keenetic-tailscale-lan-refresh.lock
  [ -f /opt/etc/crontab ] && sed -i '/keenetic-tailscale-watchdog/d' /opt/etc/crontab
  if [ "$_rm_opkgtun" = 1 ]; then
    ndmc -c "no interface OpkgTun0" >/dev/null 2>&1 && ndmc -c "system configuration save" >/dev/null 2>&1 &&
      ok "Интерфейс OpkgTun0 удалён из KeeneticOS" || warn "Не удалось удалить OpkgTun0 — удалите в веб-интерфейсе вручную."
  fi
  if [ "$_rm_swap" = 1 ]; then
    swapoff /opt/swapfile 2>/dev/null; rm -f /opt/swapfile /opt/etc/init.d/S01swap; ok "Swap-файл удалён"
  fi
  # shellcheck disable=SC2086
  [ -n "$_dirs" ] && rm -rf $_dirs
  LOG_READY=; rm -f "$LOG"

  # Проверка, что ничего не осталось
  _left=
  pidof tailscaled >/dev/null 2>&1 && _left="$_left процесс-tailscaled"
  for _f in /opt/bin/tailscale /opt/bin/tailscaled /opt/sbin/tailscale /opt/sbin/tailscaled; do [ -e "$_f" ] && _left="$_left $_f"; done
  $GREP -l 'tailscale' /opt/etc/init.d/S* >/dev/null 2>&1 && _left="$_left init-скрипт"
  opkg status tailscale 2>/dev/null | $GREP -q '^Package' && _left="$_left пакет-opkg"
  ip link show tailscale0 >/dev/null 2>&1 && _left="$_left tailscale0"
  [ -e "$LAN_HELPER" ] && _left="$_left $LAN_HELPER"
  { [ -f /opt/var/spool/cron/crontabs/root ] && $GREP -qF keenetic-tailscale /opt/var/spool/cron/crontabs/root; } && _left="$_left задача-cron"
  if [ -z "$_left" ]; then ok "Tailscale полностью удалён из Entware."
  else warn "Остались:$_left"; fi
  say ""
  say "    Пакет cron (если ставился для watchdog) оставлен — он может использоваться другими программами."
  say "    На VPS удалите узел из Headscale:"
  say "      sudo headscale nodes list"
  say "      sudo headscale nodes delete -i <ID>"
}

# Состояние автообновления LAN-адреса (для status/doctor и после доустановки)
lan_refresh_status() {
  _br0=$(ip -4 addr show dev br0 2>/dev/null | awk '$1=="inet"{split($2,a,"/");print a[1];exit}')
  if [ ! -f "$LAN_HELPER" ]; then
    say "    Автообновление LAN: не установлено (доустановка: $SELF lan-refresh)"
    return 0
  fi
  _cron="НЕТ задачи cron"
  if pidof crond cron >/dev/null 2>&1; then
    detect_lan_cron >/dev/null 2>&1 && lan_crontab -l 2>/dev/null | $GREP -qF "$LAN_CRON_MARK" && _cron="cron: $LAN_CRON, раз в минуту"
  else
    _cron="cron НЕ запущен"
  fi
  say "    Автообновление LAN: установлено, $_cron, адрес br0: ${_br0:-?}"
  if [ -s "$LAN_RULES" ]; then
    while read -r _k _e _p _h; do
      _m=; [ "$_h" = "$_br0" ] || _m="  <-- ожидает обновления"
      say "      $_k :$_e → $_h:$_p$_m"
    done <"$LAN_RULES"
  else
    say "      файл правил $LAN_RULES отсутствует или пуст"
  fi
  if [ -s /opt/var/log/keenetic-tailscale-lan-refresh.log ]; then
    say "      последние записи журнала:"
    tail -n 5 /opt/var/log/keenetic-tailscale-lan-refresh.log | sed 's/^/        /'
  fi
}

# Доустановка автообновления LAN-адреса на роутер, где Tailscale и Serve уже
# настроены (установщиком 1.0/1.1 или вручную по runbook). Заодно предлагает
# исправить правила, которые уже указывают на прежний LAN-адрес роутера.
cmd_lan_refresh() {
  detect_tailscale; detect_lan; load_config
  [ -n "$LAN_IP" ] || LAN_IP=$SAVED_LAN_IP
  [ -n "$TS" ] || die "Tailscale не установлен. Установка: $SELF install"
  [ "$(backend_state)" = Running ] || die "Tailscale не подключён (состояние: ${TS_STATE:-?}). Проверьте: $SELF status"
  ver_ge "$TS_VER" 1.52 || die "Tailscale $TS_VER слишком старый для Serve (нужен ≥ 1.52). Обновите: $SELF update"
  step "Автообновление LAN-адреса в правилах Serve"
  while :; do
    ask LAN_IP "Текущий LAN-адрес роутера (br0)" "$LAN_IP"
    valid_ip "$LAN_IP" && break; warn "Неверный IPv4-адрес"
    [ "$ASSUME_YES" = 1 ] && die "Неверный LAN IP"
  done
  ensure_jq || die "Не удалось установить jq (opkg install jq)."
  scan_ports
  _local_ips=" $(ip -4 addr 2>/dev/null | awk '$1=="inet"{split($2,a,"/");printf "%s ",a[1]}')"
  serve_json | /opt/bin/jq -r '
    (.Web // {} | to_entries[] | (.key | split(":") | last) as $e
      | (.value.Handlers["/"].Proxy // empty) | select(startswith("http://"))
      | ltrimstr("http://") | rtrimstr("/") | split(":") | select(length == 2)
      | "http \($e) \(.[0]) \(.[1])"),
    (.TCP // {} | to_entries[] | .key as $e | (.value.TCPForward // empty)
      | split(":") | select(length == 2) | "tcp \($e) \(.[0]) \(.[1])")' >"$WORK/serve-rules" 2>/dev/null
  if [ ! -s "$WORK/serve-rules" ]; then
    warn "В Serve нет правил с проксированием на IPv4-адрес. Настройте проброс: $SELF serve"
    return 0
  fi
  info "Текущие правила Serve:"
  "$TS" serve status 2>/dev/null | sed 's/^/    /'
  SERVICES=; _loop_n=0
  while read -r _k _e _h _p; do
    valid_ip "$_h" || continue
    case "$_h" in 127.*) continue ;; esac
    _best=$(port_target_host "$_p" "$_k")
    if [ "$_h" != "$LAN_IP" ]; then
      case "$_local_ips" in *" $_h "*) continue ;; esac   # другой интерфейс роутера (гостевая сеть и т.п.)
      # Адрес не принадлежит роутеру: это прежний LAN-адрес или другое устройство в сети (NAS, камера)
      warn "Правило :$_e ($_k) ведёт на $_h:$_p — этого адреса на роутере нет."
      if port_listening "$_p"; then
        _dflt=y; say "    На роутере порт $_p слушается — похоже, это прежний адрес роутера."
      else
        _dflt=n; say "    Порт $_p на роутере не слушается — возможно, это другое устройство в сети; тогда не меняйте."
      fi
    elif [ "$_best" = 127.0.0.1 ]; then
      # Сервис слушает все адреса: через 127.0.0.1 правило переживёт смену LAN-адреса
      _dflt=y
      if [ "$_k" = http ]; then
        _code=$(http_code "http://127.0.0.1:$_p/")
        case "$_code" in 000|403|"") _dflt=n ;; esac
      fi
      [ "$_dflt" = y ] || { SERVICES="$SERVICES
$_k $_e $_k://$_h:$_p port_$_e"; continue; }
      info "Сервис на порту $_p слушает все адреса: правило :$_e можно направить на 127.0.0.1 — тогда смена LAN-адреса его не затронет."
    else
      SERVICES="$SERVICES
$_k $_e $_k://$_h:$_p port_$_e"
      continue
    fi
    _new=$_best; [ "$_dflt" = y ] || _new=$LAN_IP
    if yesno "  Перенаправить :$_e на $_new:$_p?" "$_dflt"; then
      if "$TS" serve --bg --"$_k"="$_e" "$_k://$_new:$_p" >"$WORK/serve.out" 2>&1; then
        ok ":$_e → $_k://$_new:$_p"
        _h=$_new; _loop_n=$((_loop_n + 1))
      else
        err "Не удалось изменить правило :$_e"; sed 's/^/    /' "$WORK/serve.out"
      fi
    fi
    # Отслеживаются только правила на LAN-адрес; на 127.0.0.1 обновлять нечего
    [ "$_h" = "$LAN_IP" ] && SERVICES="$SERVICES
$_k $_e $_k://$_h:$_p port_$_e"
  done <"$WORK/serve-rules"
  rm -f "$WORK/serve-rules"
  SERVICES=$(echo "$SERVICES" | sed '/^$/d')
  if [ -z "$SERVICES" ]; then
    if [ "$_loop_n" -gt 0 ]; then ok "Все правила Serve ведут на 127.0.0.1 — смена LAN-адреса им не страшна, автообновление не требуется."
    else warn "Нет правил Serve, ведущих на $LAN_IP — отслеживать нечего. Настройте проброс: $SELF serve"; fi
    return 0
  fi
  say "    Будут отслеживаться:"
  echo "$SERVICES" | awk '{printf "      :%s → %s\n", $2, $3}'
  configure_lan_refresh
  # Сразу один прогон, чтобы проверить работу задачи
  [ -f "$LAN_HELPER" ] && [ -s "$LAN_RULES" ] && /bin/sh "$LAN_HELPER"
  step "Результат"
  lan_refresh_status
  case "$(lan_refresh_status 2>/dev/null | head -n1)" in
    *"раз в минуту"*) ok "Готово: при смене LAN-адреса правила Serve обновятся в течение минуты." ;;
    *) warn "Автообновление не активно — см. сообщения выше." ;;
  esac
}

cmd_serve() {
  detect_tailscale; detect_lan; load_config
  [ -n "$LAN_IP" ] || LAN_IP=$SAVED_LAN_IP
  [ -n "$TS" ] && [ "$(backend_state)" = Running ] || die "Tailscale не запущен или не зарегистрирован. Запустите: $SELF install"
  ask LAN_IP "LAN-адрес роутера" "$LAN_IP"; valid_ip "$LAN_IP" || die "Неверный IP"
  choose_services; apply_services; configure_lan_refresh
  TS_HOSTNAME=${SAVED_HOSTNAME:-${TS_SELF_DNS%%.*}}; TUN_MODE=${SAVED_TUN_MODE:-?}; NF_MODE=${SAVED_NF_MODE:-?}; ADV_ROUTES=$SAVED_ADV_ROUTES
  save_config; print_summary
}

# ------------------------------ Установка ------------------------------------
cmd_install() {
  step "Сбор сведений о роутере"
  detect_platform; detect_arch; detect_resources; detect_tailscale; detect_lan; detect_proxy_stack
  load_config

  if [ "$IS_KEENETIC" = 1 ]; then
    ok "KeeneticOS ${RELEASE:-?}: ${DEVICE:-?} ${MODEL:+($MODEL)} ${HW_ID:+[$HW_ID]}"
  else
    warn "ndmc не отвечает — похоже, это не KeeneticOS. Скрипт рассчитан на Keenetic + Entware."
    yesno "Продолжить?" n || die "Отменено."
  fi
  say "    Архитектура: uname=$UNAME_M, Entware=${ENTWARE_ARCH:-?}, сборка Tailscale: ${TS_GOARCH:-не определена}"
  [ -n "$TS_GOARCH" ] || warn "Архитектура не распознана — возможна только установка из opkg."
  case "$ENTWARE_ARCH" in mips-*) warn "Big-endian MIPS (обычно SoC EcoNet): мало ОЗУ/флеш, Tailscale может не поместиться или работать нестабильно." ;; esac
  say "    /opt: ${OPT_DEV:-?} (${OPT_FSTYPE:-?}), свободно $(kb_to_mb "$OPT_AVAIL_KB") МБ"
  [ "$OPT_INTERNAL" = 1 ] && warn "Entware во внутренней памяти роутера: мало места и износ флеш. USB-накопитель надёжнее."
  check_memory
  if [ "$HAS_TUN" = 1 ]; then ok "/dev/net/tun есть"; else warn "/dev/net/tun нет — будет использован userspace-режим (Serve в нём работает)."; fi
  [ -n "$WAN_CGNAT" ] && warn "У провайдера CGNAT-адрес $WAN_CGNAT из 100.64.0.0/10 — тот же диапазон, что у Tailscale. Рекомендован netfilter=off."
  [ -n "$PROXY_STACK" ] && {
    warn "Работает прокси: $PROXY_STACK. Если он перехватывает трафик самого роутера (TUN/redirect OUTPUT),"
    warn "исключите из проксирования домен Headscale, 100.64.0.0/10 и UDP 41641/3478 (DIRECT)."
  }
  if [ -n "$TS" ]; then
    info "Tailscale уже установлен: $TS_VER ($TS_SOURCE), демонов: $TSD_COUNT, состояние: ${TS_STATE:-не запущен}"
    [ -n "$TS_CONTROL" ] && say "    Сервер управления: $TS_CONTROL"
    [ -n "$TS_SELF_IP" ] && say "    Узел: $TS_SELF_DNS ($TS_SELF_IP)"
  fi

  check_time
  check_headscale

  # ----------------------------- Вопросы ------------------------------------
  step "Параметры подключения"
  ask HS_URL  "Адрес Headscale" "$HS_URL"
  ask HS_USER "Пользователь Headscale" "$HS_USER"

  _defname=${SAVED_HOSTNAME:-${TS_SELF_DNS%%.*}}
  if [ -z "$_defname" ]; then
    _defname=$(slugify "${DEVICE:-${MODEL:-keenetic}}")
    [ -n "$LAN_MAC" ] && _defname="$_defname-$(echo "$LAN_MAC" | tr -d ':' | tail -c 5)"
  fi
  while :; do
    ask TS_HOSTNAME "Уникальное имя узла (латиница, цифры, дефис)" "$_defname"
    TS_HOSTNAME=$(echo "$TS_HOSTNAME" | tr 'A-Z' 'a-z')
    valid_hostname "$TS_HOSTNAME" && break
    warn "Имя должно состоять из a-z, 0-9 и «-», не начинаться и не заканчиваться дефисом."
    [ "$ASSUME_YES" = 1 ] && die "Неверное имя узла"
  done

  while :; do
    ask LAN_IP "LAN-адрес роутера" "${LAN_IP:-$SAVED_LAN_IP}"
    valid_ip "$LAN_IP" && break; warn "Неверный IPv4-адрес"
    [ "$ASSUME_YES" = 1 ] && die "Неверный LAN IP"
  done
  [ -n "$LAN_CIDR" ] || LAN_CIDR="$(echo "$LAN_IP" | cut -d. -f1-3).0/24"

  # Нужна ли установка/переустановка
  DO_INSTALL=0; DO_REGISTER=1; FORCE_REREG=0
  if [ -z "$TS" ]; then
    DO_INSTALL=1
  else
    if [ "$TSD_COUNT" -gt 1 ]; then
      warn "Запущено несколько tailscaled ($TSD_PIDS). Init-скрипты: $TS_INITS"
      warn "Оставлю один демон через $INIT."
    fi
    if [ -n "$TS_VER" ] && ! ver_ge "$TS_VER" 1.52; then
      warn "Версия $TS_VER слишком старая для Serve — потребуется обновление."
      DO_INSTALL=1
    elif yesno "Переустановить/обновить Tailscale?" n; then DO_INSTALL=1; fi
    if [ "$TS_STATE" = Running ]; then
      if same_server; then
        if yesno "Узел уже зарегистрирован на $HS_URL как ${TS_SELF_DNS%%.*}. Оставить регистрацию?" y; then DO_REGISTER=0; else FORCE_REREG=1; fi
      else
        warn "Узел зарегистрирован на другом сервере: ${TS_CONTROL:-?} — будет перерегистрирован."
        FORCE_REREG=1
      fi
    fi
  fi

  INSTALL_METHOD=none
  if [ "$DO_INSTALL" = 1 ]; then
    spin_run "Обновление списка пакетов Entware" opkg update || warn "opkg update завершился с ошибкой (время? интернет? репозиторий?)"
    _avail=$(opkg info tailscale 2>/dev/null | sed -n 's/^Version: *//p' | head -n1)
    _avail_v=$(echo "$_avail" | sed 's/-.*//')
    say "    Entware: ${_avail:-пакета tailscale нет}"
    if [ -n "$_avail" ] && ver_ge "$_avail_v" 1.52; then _dm=1; else _dm=2; fi
    say "    1) Пакет Entware (opkg) — проверен на ваших MIPSel/ARM64, обновляется через opkg"
    say "    2) Официальная статическая сборка pkgs.tailscale.com ($TS_GOARCH) — новее, если в Entware старая/нет"
    ask_choice _m "Источник установки (1/2)" "$_dm" "1 2"
    case "$_m" in 2) INSTALL_METHOD=static ;; *) INSTALL_METHOD=opkg ;; esac
  fi

  if [ "$HAS_TUN" = 1 ]; then _dt=1; else _dt=2; fi
  say "    Режим интерфейса:"
  say "    1) TUN tailscale0 — обычный режим, доступ к узлу по IP 100.x тоже возможен"
  say "    2) userspace — без ядра/TUN, меньше конфликтов с прошивкой; доступ только через Serve"
  ask_choice _t "Режим интерфейса (1/2)" "${_dt}" "1 2"
  [ "$_t" = 2 ] && TUN_MODE=userspace-networking || TUN_MODE=tailscale0
  [ "$TUN_MODE" = tailscale0 ] && [ "$HAS_TUN" = 0 ] && { warn "TUN недоступен — выбран userspace."; TUN_MODE=userspace-networking; }
  if [ -f "$INIT" ] && $GREP -q -- '--tun=opkgtun0' "$INIT"; then
    if ndmc -c "show interface OpkgTun0" 2>/dev/null | $GREP -q 'id: OpkgTun0'; then
      info "Найден рабочий OpkgTun0 (TailScaleKeen)."
      yesno "Оставить OpkgTun0 (не менять --tun)?" y && TUN_MODE=opkgtun0
    else
      warn "init-скрипт использует --tun=opkgtun0, но интерфейса OpkgTun0 в KeeneticOS нет (прошивка без OpkgTun)."
      warn "Будет заменено на --tun=$TUN_MODE (копия init-скрипта сохранится в $BACKUP_DIR)."
    fi
  fi

  NF_MODE=off
  if [ "$TUN_MODE" != userspace-networking ]; then
    say "    Firewall Tailscale (netfilter): off — Tailscale не трогает iptables KeeneticOS"
    say "    (обходит ошибки ts-input/netlink; доступ к сервисам идёт через Serve). on — стандартное поведение."
    ask_choice NF_MODE "netfilter-mode (off/on)" "${SAVED_NF_MODE:-off}" "off on nodivert"
  fi

  ADV_ROUTES=
  if yesno "Сделать роутер subnet-router для доступа ко ВСЕЙ локальной сети $LAN_CIDR (камеры, NAS)? Экспериментально" n; then
    warn "Если на других роутерах та же подсеть ($LAN_CIDR), маршруты будут конфликтовать — подсети должны быть уникальны."
    ask ADV_ROUTES "Подсеть для объявления" "$LAN_CIDR"
  fi

  AUTH_MODE=interactive
  if [ -n "$TS_AUTHKEY" ]; then AUTH_MODE=key
  elif [ "$DO_REGISTER" = 1 ]; then
    say "    Способ регистрации:"
    say "    1) Ссылка + команда на VPS (sudo headscale auth register ...) — ничего секретного не вводится здесь"
    say "    2) Pre-auth key (sudo headscale preauthkeys create --user <user> --expiration 1h) — без захода на VPS во время установки"
    ask_choice _a "Способ регистрации (1/2)" 1 "1 2"
    if [ "$_a" = 2 ]; then AUTH_MODE=key; ask_secret TS_AUTHKEY "Вставьте pre-auth key (ввод скрыт)"; [ -n "$TS_AUTHKEY" ] || die "Пустой ключ"; fi
  fi

  USE_MEMLIMIT=0; DO_SWAP=0
  if [ "$LOW_RAM" = 1 ]; then
    yesno "Ограничить память tailscaled (GOMEMLIMIT=48MiB)?" y && USE_MEMLIMIT=1
    [ "${SWAP_TOTAL_KB:-0}" -eq 0 ] && [ "$OPT_INTERNAL" = 0 ] && yesno "Создать swap-файл на /opt?" y && DO_SWAP=1
  fi
  DO_WATCHDOG=0
  yesno "Включить watchdog (перезапуск tailscaled каждые 5 мин, если упал; при необходимости установит cron)?" y && DO_WATCHDOG=1

  choose_services

  # ----------------------------- План ---------------------------------------
  step "План"
  say "    Headscale:   $HS_URL (пользователь $HS_USER)"
  say "    Имя узла:    $TS_HOSTNAME"
  say "    LAN IP:      $LAN_IP"
  say "    Установка:   $([ "$DO_INSTALL" = 1 ] && echo "$INSTALL_METHOD" || echo "не требуется ($TS_VER)")"
  say "    Интерфейс:   $TUN_MODE, netfilter: $NF_MODE"
  say "    Регистрация: $([ "$DO_REGISTER" = 1 ] && echo "$AUTH_MODE" || echo "сохранить текущую")"
  [ -n "$ADV_ROUTES" ] && say "    Маршрут:     $ADV_ROUTES"
  say "    Serve:"; echo "$SERVICES" | awk 'NF{gsub("_"," ",$4); printf "      :%s → %s  (%s)\n",$2,$3,$4}'
  [ "$DO_SWAP" = 1 ] && say "    Swap:        да"
  [ "$DO_WATCHDOG" = 1 ] && say "    Watchdog:    да"
  yesno "Выполнить?" y || die "Отменено пользователем — изменений не было."

  # ----------------------------- Выполнение ---------------------------------
  [ "$DO_SWAP" = 1 ] && create_swap
  if [ "$DO_INSTALL" = 1 ]; then
    if [ "$INSTALL_METHOD" = opkg ]; then
      install_opkg || { warn "Установка из opkg не удалась."; yesno "Попробовать статическую сборку?" y && install_static || die "Установка не выполнена."; }
    else
      install_static || { warn "Статическая установка не удалась."; yesno "Попробовать пакет Entware?" y && install_opkg || die "Установка не выполнена."; }
    fi
  fi
  detect_tailscale
  [ -n "$TS" ] && [ -n "$TSD" ] || die "Tailscale не найден после установки."
  [ -f "$INIT" ] || write_init "$TUN_MODE"
  # Лишние init-скрипты tailscaled (двойной запуск)
  for _f in $TS_INITS; do
    [ "$_f" = "$INIT" ] && continue
    warn "Отключаю дублирующий init-скрипт $_f (копия в $BACKUP_DIR)"
    backup_file "$_f"; mv "$_f" "$BACKUP_DIR/$(basename "$_f").disabled"
  done
  fix_init
  mkdir -p "$STATE_DIR"
  step "Запуск tailscaled"
  service_restart || die "tailscaled не запускается — см. вывод выше и $LOG"
  detect_tailscale
  if [ "$FORCE_REREG" != 1 ] && [ "$TS_STATE" = Running ] && same_server; then
    # Регистрация сохранилась (в т.ч. из state-файла после перезапуска) — повторный вход не нужен
    ts_apply_prefs || {
      if yesno "Перерегистрировать узел (IP может смениться)?" n; then ts_register || die "Регистрация не выполнена."; fi
    }
  else
    ts_register || die "Регистрация не выполнена. Повторите: $SELF install"
  fi
  apply_services
  [ "$DO_WATCHDOG" = 1 ] && install_watchdog
  configure_lan_refresh
  [ -x /opt/etc/init.d/rc.unslung ] || warn "Не найден /opt/etc/init.d/rc.unslung — автозапуск Entware после перезагрузки под вопросом."
  save_config
  print_summary
}

usage() {
  cat <<EOF
keenetic-tailscale $SCRIPT_VERSION
Использование: sh install.sh [команда]
  (без команды)  установка; если Tailscale уже стоит — меню
  install    установка и настройка
  serve      перенастроить только проброс сервисов (Tailscale Serve)
  status     краткое состояние
  doctor     полная диагностика без секретов (для отправки в поддержку/нейросети)
  update     обновить Tailscale (opkg или статическая сборка) с откатом при сбое
  lan-refresh  доустановить автообновление LAN-адреса в правилах Serve (для уже настроенных роутеров)
  uninstall  полностью удалить Tailscale из Entware (пакет, бинарники, автозапуск, данные, watchdog)
Через curl:  curl -fsSL <url>/install.sh | sh -s -- uninstall
Переменные: HS_URL, HS_USER, TS_DOMAIN, TS_AUTHKEY, ASSUME_YES=1, TS_TRACK=stable|unstable,
            UNINSTALL_CONFIRM=1 (удаление без вопроса подтверждения)
EOF
}

# --------------------------------- main --------------------------------------
main() {
  pick_grep
  [ "$(id -u 2>/dev/null)" = 0 ] || { echo "Запустите от root (SSH Entware)." >&2; exit 1; }
  [ -x /opt/bin/opkg ] || { echo "Entware не найден (/opt/bin/opkg). Сначала установите Entware." >&2; exit 1; }
  mkdir -p "$WORK" "$CONF_DIR" /opt/var/log 2>/dev/null
  LOG_READY=1
  if ! mkdir "$WORK/lock" 2>/dev/null; then
    _lp=$(cat "$WORK/lock/pid" 2>/dev/null)
    if [ -n "$_lp" ] && kill -0 "$_lp" 2>/dev/null; then
      echo "Скрипт уже выполняется (PID $_lp)." >&2; exit 1
    fi
    echo "Найдена блокировка прерванного запуска — снимаю." >&2
  fi
  echo $$ >"$WORK/lock/pid"
  log "===== keenetic-tailscale $SCRIPT_VERSION: ${1:-install} ====="
  printf '%skeenetic-tailscale %s%s — удалённый доступ через Headscale\n' "$C_W" "$SCRIPT_VERSION" "$C_0"
  [ "$HAVE_TTY" = 1 ] || warn "Нет терминала: используются значения по умолчанию/из переменных окружения."
  check_session
  # Если сессия идёт через Tailscale, обрыв SSH не должен убивать скрипт посреди установки
  [ "$OVER_TS" = 1 ] && trap '' HUP
  # Без аргументов и с уже установленным Tailscale — показать меню (удобно при запуске через curl | sh)
  _cmd=$1
  _interactive_menu=0
  if [ -z "$_cmd" ] && [ "$HAVE_TTY" = 1 ] && [ "$ASSUME_YES" != 1 ] &&
     { [ -x /opt/bin/tailscale ] || [ -x /opt/sbin/tailscaled ] || [ -x /opt/bin/tailscaled ]; }; then
    _interactive_menu=1
  fi
  while :; do
  if [ "$_interactive_menu" = 1 ]; then
    say ""
    say "Tailscale уже установлен на этом роутере. Что сделать?"
    say "    ${C_G}1) Установить / перенастроить (рекомендуется)${C_0}"
    say "    2) Перенастроить только проброс сервисов (Serve)"
    say "    3) Показать состояние"
    say "    4) Обновить Tailscale"
    say "    5) Полностью удалить Tailscale из Entware"
    say "    6) Диагностика"
    say "    7) Автообновление LAN-адреса (доустановка / исправить после смены адреса)"
    say "    0) Выход"
    ask_choice _mi "Пункт" 1 "0 1 2 3 4 5 6 7"
    case "$_mi" in 1) _cmd=install ;; 2) _cmd=serve ;; 3) _cmd=status ;; 4) _cmd=update ;;
                   5) _cmd=uninstall ;; 6) _cmd=doctor ;; 7) _cmd=lan-refresh ;; 0) cleanup; exit 0 ;; esac
  fi
  case "${_cmd:-install}" in
    install)   detect_fetch; cmd_install ;;
    serve)     detect_fetch; cmd_serve ;;
    status)    cmd_status ;;
    doctor)    detect_fetch; cmd_doctor ;;
    update)    detect_fetch; cmd_update ;;
    uninstall|purge|remove) cmd_uninstall; _interactive_menu=0 ;;
    lan-refresh|lan) detect_fetch; cmd_lan_refresh ;;
    help|-h|--help) usage ;;
    *) usage; cleanup; exit 1 ;;
  esac
  [ "$_interactive_menu" = 1 ] || break
  done
  cleanup
}

main "$@"
