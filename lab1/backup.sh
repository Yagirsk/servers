#!/bin/bash
# backup.sh — архивирует содержимое каталога и отправляет архив на первый
# найденный в заданной сети FTP-сервер.
#
# Запуск:
#   backup.sh <каталог> <IP/префикс>     пример: backup.sh /srv/data 192.168.1.0/24
#   backup.sh <каталог> <IP> <маска>     пример: backup.sh /srv/data 192.168.1.0 255.255.255.0
#
# Каталог задаётся абсолютным путём. Архивируется только его содержимое
# (cd в каталог + tar .), без полного пути /a/b/c/d.
#
# Переменные окружения (необязательные):
#   FTP_USER, FTP_PASS — учётные данные FTP (по умолчанию анонимный доступ)
#   FTP_DIR            — каталог на FTP-сервере (по умолчанию корень)
#
# Коды возврата: 0 — архив доставлен; 1 — ошибка аргументов/архивации;
#                2 — FTP-сервер в сети не найден.

set -u
# Явный PATH: в cron и systemd окружение минимальное.
PATH=/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin
export PATH
export LC_ALL=C

log() { printf '%s %s\n' "$(date '+%F %T')" "$*" >&2; }
die() { log "ОШИБКА: $*"; exit 1; }

usage() {
    cat >&2 <<'EOF'
Использование:
  backup.sh <каталог> <IP/префикс>            (например 192.168.1.0/24)
  backup.sh <каталог> <IP> <маска-4-октета>   (например 192.168.1.0 255.255.255.0)
EOF
    exit 1
}

# IP в 32-битное число. 10# — чтобы октеты с ведущим нулём не стали восьмеричными.
ip2int() {
    local a b c d
    IFS=. read -r a b c d <<< "$1"
    echo $(( (10#$a << 24) | (10#$b << 16) | (10#$c << 8) | 10#$d ))
}

int2ip() {
    echo "$(( ($1 >> 24) & 255 )).$(( ($1 >> 16) & 255 )).$(( ($1 >> 8) & 255 )).$(( $1 & 255 ))"
}

valid_ip() {
    local ip=$1 o
    [[ $ip =~ ^[0-9]{1,3}(\.[0-9]{1,3}){3}$ ]] || return 1
    local IFS=.
    for o in $ip; do
        (( 10#$o <= 255 )) || return 1
    done
    return 0
}

# ---------- разбор аргументов ----------

(( $# == 2 || $# == 3 )) || usage

DIR=$1
[[ $DIR == /* ]] || die "каталог должен быть задан абсолютным путём: $DIR"
shopt -s extglob
DIR=${DIR%%+(/)}                # убрать хвостовые слэши
[[ -n $DIR ]] || DIR=/
[[ $DIR != / ]] || die "резервное копирование корня / не поддерживается"
[[ -d $DIR ]] || die "не каталог или не существует: $DIR"
[[ -r $DIR && -x $DIR ]] || die "нет прав на чтение каталога: $DIR"

if (( $# == 2 )); then
    [[ $2 == */* ]] || usage
    IP=${2%/*}
    PREFIX=${2#*/}
    [[ $PREFIX =~ ^[0-9]{1,2}$ ]] || die "неверный префикс: $PREFIX"
    PREFIX=$(( 10#$PREFIX ))
    (( PREFIX <= 32 )) || die "префикс должен быть 0..32: $PREFIX"
    MASK=$(( (0xFFFFFFFF << (32 - PREFIX)) & 0xFFFFFFFF ))
else
    IP=$2
    valid_ip "$3" || die "неверная маска: $3"
    MASK=$(ip2int "$3")
fi
valid_ip "$IP" || die "неверный IP-адрес: $IP"

# Маска обязана быть непрерывной (111..1100..0), иначе это не сетевая маска.
WILDCARD=$(( ~MASK & 0xFFFFFFFF ))
(( (WILDCARD & (WILDCARD + 1)) == 0 )) || die "маска не является сетевой (не непрерывная): ${3:-$MASK}"

# Диапазон перебора: адреса хостов, без адреса сети и широковещательного.
# /32 — один адрес, /31 — оба адреса (RFC 3021).
IPINT=$(ip2int "$IP")
NET=$(( IPINT & MASK ))
BCAST=$(( NET | WILDCARD ))
if (( WILDCARD <= 1 )); then
    FIRST=$NET
    LAST=$BCAST
else
    FIRST=$(( NET + 1 ))
    LAST=$(( BCAST - 1 ))
fi

# ---------- подготовка ----------

for tool in tar curl timeout flock mktemp basename; do
    command -v "$tool" >/dev/null 2>&1 || die "не найдена утилита: $tool"
done

# Защита от параллельных запусков (cron мог стартовать, пока прошлый ещё идёт).
exec 9>/tmp/backup_sh.lock
flock -n 9 || die "другая копия скрипта уже запущена"

BASE=$(basename "$DIR")
STAMP=$(date +%Y%m%d_%H%M%S)
WORK=$(mktemp -d "${TMPDIR:-/tmp}/backup.XXXXXX") || die "не удалось создать временный каталог"
trap 'rm -rf "$WORK"' EXIT
ARCHIVE="$WORK/${BASE}_${STAMP}.tar.gz"
NAME=$(basename "$ARCHIVE")

log "архивирую содержимое $DIR"
# Переходим в каталог и пакуем '.', чтобы в архиве не было полного пути.
( cd "$DIR" && tar -czf "$ARCHIVE" . ) || die "не удалось создать архив $ARCHIVE"

CURL_AUTH=()
if [[ -n ${FTP_USER:-} ]]; then
    CURL_AUTH=(--user "${FTP_USER}:${FTP_PASS:-}")
fi
RDIR=${FTP_DIR:-}
[[ -z $RDIR || $RDIR == */ ]] || RDIR="$RDIR/"

# ---------- поиск FTP-сервера и отправка ----------

log "поиск FTP: $(int2ip "$FIRST") .. $(int2ip "$LAST") ($(( LAST - FIRST + 1 )) адресов)"
for (( a = FIRST; a <= LAST; a++ )); do
    ip=$(int2ip "$a")
    # Быстрая проверка порта 21 встроенным /dev/tcp bash, с таймаутом.
    timeout 2 bash -c "exec 3<>/dev/tcp/$ip/21" 2>/dev/null || continue
    log "порт 21 открыт на $ip — проверяю FTP"
    # FTP считается найденным, если удалось залогиниться и получить листинг.
    if curl -sf --connect-timeout 5 --max-time 15 \
        ${CURL_AUTH[@]+"${CURL_AUTH[@]}"} \
        --list-only "ftp://$ip/$RDIR" >/dev/null 2>&1; then
        log "FTP-сервер найден: $ip, отправляю $NAME"
        if curl -fsS --connect-timeout 5 --max-time 600 \
            ${CURL_AUTH[@]+"${CURL_AUTH[@]}"} \
            -T "$ARCHIVE" "ftp://$ip/$RDIR$NAME"; then
            log "готово: $NAME доставлен на $ip"
            exit 0
        fi
        log "отправка на $ip не удалась — продолжаю поиск"
    fi
done

log "FTP-сервер в заданной сети не найден"
exit 2