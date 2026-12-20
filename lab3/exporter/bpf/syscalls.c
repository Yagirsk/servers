/* Счётчики системных вызовов: по имени syscall и по имени процесса. */
#include <u/linux/ptrace.h>

struct comm_key_t {
    char comm[16];
};

BPF_HASH(syscall_counts, u32, u64);
BPF_HASH(process_counts, struct comm_key_t, u64);

TRACEPOINT_PROBE(raw_syscalls, sys_enter) {
    u32 id = (u32)args->id;
    u64 zero = 0, *val;

    val = syscall_counts.lookup_or_try_init(&id, &zero);
    if (val)
        __sync_fetch_and_add(val, 1);

    struct comm_key_t key = {};
    bpf_get_current_comm(&key.comm, sizeof(key.comm));
    val = process_counts.lookup_or_try_init(&key, &zero);
    if (val)
        __sync_fetch_and_add(val, 1);
    return 0;
}
