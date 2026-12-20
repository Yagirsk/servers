#!/usr/bin/env python3
"""Prometheus-экспортёр eBPF-счётчиков (кастомный клиент на BCC).

Метрики:
  ebpf_syscalls_total{syscall}           — системные вызовы по имени syscall
  ebpf_process_syscalls_total{comm}      — системные вызовы по имени процесса
  ebpf_block_io_total{device,op}         — завершённые запросы блочного I/O
  ebpf_block_io_bytes_total{device,op}   — байты блочного I/O
  ebpf_block_io_latency_seconds          — гистограмма задержек блочного I/O
  ebpf_tcp_connects_total{comm}          — исходящие TCP-соединения

Запуск (нужен root): sudo python3 exporter.py --port 9435
Зависимости: python3-bpfcc (apt), prometheus_client (apt/pip),
linux-headers-$(uname -r) для сборки BCC-программ под текущее ядро.
"""

import argparse
import logging
import os
import sys
import time
from pathlib import Path

from prometheus_client import REGISTRY, start_http_server
from prometheus_client.core import CounterMetricFamily, HistogramMetricFamily

try:
    from bcc import BPF
except ImportError:
    sys.exit(
        "Не найден модуль bcc. Установите: "
        "sudo apt install python3-bpfcc bpfcc-tools linux-headers-$(uname -r)"
    )

BPF_DIR = Path(__file__).resolve().parent / "bpf"
TRACEFS_CANDIDATES = ("/sys/kernel/tracing", "/sys/kernel/debug/tracing")
OP_NAMES = {
    "R": "read",
    "W": "write",
    "D": "discard",
    "F": "flush",
    "N": "none",
    "A": "readahead",
}

log = logging.getLogger("ebpf-exporter")


def load_bpf(filename):
    return BPF(text=(BPF_DIR / filename).read_text())


def syscall_names():
    """id -> имя syscall из tracefs (sys_enter_<name>/id)."""
    names = {}
    for root in TRACEFS_CANDIDATES:
        events = Path(root) / "events" / "syscalls"
        if not events.is_dir():
            continue
        for entry in events.iterdir():
            if not entry.name.startswith("sys_enter_"):
                continue
            try:
                names[int((entry / "id").read_text().strip())] = entry.name[
                    len("sys_enter_"):
                ]
            except (OSError, ValueError):
                continue
        if names:
            break
    return names


def partitions():
    """(major, minor) -> имя устройства из /proc/partitions."""
    devs = {}
    try:
        with open("/proc/partitions") as f:
            for line in f:
                fields = line.split()
                if len(fields) == 4 and fields[0].isdigit():
                    devs[(int(fields[0]), int(fields[1]))] = fields[3]
    except OSError:
        pass
    return devs


def cstr(raw):
    return bytes(raw).split(b"\x00", 1)[0].decode("utf-8", "replace")


class EbpfCollector:
    def __init__(self):
        self.syscall_names = syscall_names()
        self.partitions = partitions()

        self.syscalls = load_bpf("syscalls.c")
        self.block_io = load_bpf("block_io.c")
        self.tcp = load_bpf("tcp_connect.c")
        self.tcp.attach_kprobe(event="tcp_v4_connect", fn_name="trace_v4_connect")
        try:
            self.tcp.attach_kprobe(event="tcp_v6_connect", fn_name="trace_v6_connect")
        except Exception:
            log.warning("tcp_v6_connect недоступен (IPv6 выключен?), пропускаю")

    def device_name(self, dev):
        major, minor = dev >> 20, dev & 0xFFFFF
        name = self.partitions.get((major, minor))
        if name is None:
            self.partitions = partitions()
            name = self.partitions.get((major, minor), f"{major}:{minor}")
        return name

    def collect(self):
        syscalls = CounterMetricFamily(
            "ebpf_syscalls_total", "System calls by syscall name", labels=["syscall"]
        )
        for k, v in self.syscalls["syscall_counts"].items():
            name = self.syscall_names.get(k.value, f"syscall_{k.value}")
            syscalls.add_metric([name], v.value)
        yield syscalls

        process = CounterMetricFamily(
            "ebpf_process_syscalls_total",
            "System calls by process name",
            labels=["comm"],
        )
        for k, v in self.syscalls["process_counts"].items():
            process.add_metric([cstr(k.comm)], v.value)
        yield process

        io_count = CounterMetricFamily(
            "ebpf_block_io_total",
            "Completed block I/O requests",
            labels=["device", "op"],
        )
        for k, v in self.block_io["io_count"].items():
            io_count.add_metric(
                [self.device_name(k.dev), OP_NAMES.get(chr(k.op), "other")], v.value
            )
        yield io_count

        io_bytes = CounterMetricFamily(
            "ebpf_block_io_bytes_total", "Block I/O bytes", labels=["device", "op"]
        )
        for k, v in self.block_io["io_bytes"].items():
            io_bytes.add_metric(
                [self.device_name(k.dev), OP_NAMES.get(chr(k.op), "other")], v.value
            )
        yield io_bytes

        # Гистограмма: слот i = log2(задержка в мкс), граница бакета 2^i мкс.
        latency = HistogramMetricFamily(
            "ebpf_block_io_latency_seconds", "Block I/O completion latency"
        )
        slots = {}
        for k, v in self.block_io["io_latency"].items():
            slots[k.slot] = slots.get(k.slot, 0) + v.value
        buckets = []
        total = 0
        for slot in sorted(slots):
            total += slots[slot]
            buckets.append((format(2.0**slot * 1e-6, "g"), total))
        buckets.append(("+Inf", total))
        latency.add_metric([], buckets)
        yield latency

        tcp = CounterMetricFamily(
            "ebpf_tcp_connects_total",
            "Outgoing TCP connections by process name",
            labels=["comm"],
        )
        for k, v in self.tcp["tcp_connects"].items():
            tcp.add_metric([cstr(k.comm)], v.value)
        yield tcp


def main():
    parser = argparse.ArgumentParser(description="eBPF counters Prometheus exporter")
    parser.add_argument("--port", type=int, default=9435)
    parser.add_argument("--addr", default="0.0.0.0")
    args = parser.parse_args()

    logging.basicConfig(level=logging.INFO, format="%(asctime)s %(levelname)s %(message)s")
    if os.geteuid() != 0:
        sys.exit("Нужен root: sudo python3 exporter.py")

    REGISTRY.register(EbpfCollector())
    start_http_server(args.port, args.addr)
    log.info("Экспортёр слушает %s:%d/metrics", args.addr, args.port)
    while True:
        time.sleep(60)


if __name__ == "__main__":
    main()
