#!/usr/bin/env bash
# Часть 1: поллинг через ps.
# Считает уникальные реальные процессы (без ядерных потоков) за DURATION секунд.
# Запуск: bash part1_ps.sh [DURATION=10] [INTERVAL=0.05]
set -u
DURATION="${1:-10}"
INTERVAL="${2:-0.05}"

declare -A seen=()
samples=0
tmp=$(mktemp)
trap 'rm -f "$tmp"' EXIT

end=$((SECONDS + DURATION))
while (( SECONDS < end )); do
    ps -eo pid=,args= > "$tmp"
    # Ядерные потоки ps показывает как [имя] — отсекаем их через awk
    while read -r pid; do
        seen["$pid"]=1
    done < <(awk '$2 !~ /^\[/ {print $1}' "$tmp")
    samples=$((samples + 1))
    sleep "$INTERVAL"
done

echo "Время поллинга: ${DURATION} с (интервал ${INTERVAL} с, опросов: ${samples})"
echo "Уникальных процессов, увиденных ps: ${#seen[@]}"