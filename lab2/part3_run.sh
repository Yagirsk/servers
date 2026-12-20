#!/usr/bin/env bash
# Часть 3: одновременный запуск поллинга ps (часть 1) и bpftrace (часть 2) под нагрузкой.
# Запуск: bash part3_run.sh [DURATION=10]  (сам поднимет sudo для bpftrace)
set -u
DURATION="${1:-10}"
cd "$(dirname "$0")"

if [[ $EUID -ne 0 ]]; then
    exec sudo bash "$0" "$@"
fi

command -v bpftrace >/dev/null 2>&1 || { echo "bpftrace не найден: sudo apt install bpftrace"; exit 1; }

bpf_out=$(mktemp)
poll_out=$(mktemp)
load_out=$(mktemp)
trap 'rm -f "$bpf_out" "$poll_out" "$load_out"' EXIT

bash ./part2_bpftrace.sh "$DURATION" >"$bpf_out" 2>&1 &
bpf_pid=$!

# Ждём, пока bpftrace прикрепит пробы, чтобы не пропустить события
for _ in $(seq 1 150); do
    grep -q "Attaching" "$bpf_out" && break
    sleep 0.1
done

bash ./part1_ps.sh "$DURATION" >"$poll_out" 2>&1 &
poll_pid=$!
bash ./spawn_load.sh "$DURATION" >"$load_out" 2>&1 &
load_pid=$!

wait "$poll_pid" "$load_pid" "$bpf_pid"

echo "=== Генератор нагрузки ==="
cat "$load_out"
echo
echo "=== Часть 1: поллинг ps (user space) ==="
cat "$poll_out"
echo
echo "=== Часть 2: bpftrace (ядро) ==="
cat "$bpf_out"