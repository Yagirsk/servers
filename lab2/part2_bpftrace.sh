#!/usr/bin/env bash
DURATION="${1:-10}"
exec bpftrace -e "tracepoint:syscalls:sys_enter_clone,tracepoint:syscalls:sys_enter_clone3,tracepoint:syscalls:sys_enter_fork,tracepoint:syscalls:sys_enter_vfork { @forks = count(); } tracepoint:syscalls:sys_enter_execve { @execs = count(); } interval:s:${DURATION} { exit(); }"