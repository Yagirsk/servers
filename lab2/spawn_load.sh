#!/usr/bin/env bash
# Генератор нагрузки: короткоживущие процессы (/bin/true живёт ~1 мс).
# Запуск: bash spawn_load.sh [DURATION=10]
set -u
DURATION="${1:-10}"
n=0
end=$((SECONDS + DURATION))
while (( SECONDS < end )); do
    /bin/true
    n=$((n + 1))
done
echo "Порождено короткоживущих процессов: $n"