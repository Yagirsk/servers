/* Счётчик исходящих TCP-соединений (tcp_v4_connect / tcp_v6_connect)
 * в разрезе имени процесса. */
#include <u/linux/ptrace.h>
#include <net/sock.h>

struct comm_key_t {
    char comm[16];
};

BPF_HASH(tcp_connects, struct comm_key_t, u64);

static void count_connect(void) {
    struct comm_key_t key = {};
    bpf_get_current_comm(&key.comm, sizeof(key.comm));
    u64 zero = 0, *val = tcp_connects.lookup_or_try_init(&key, &zero);
    if (val)
        __sync_fetch_and_add(val, 1);
}

int trace_v4_connect(struct pt_regs *ctx, struct sock *sk) {
    count_connect();
    return 0;
}

int trace_v6_connect(struct pt_regs *ctx, struct sock *sk) {
    count_connect();
    return 0;
}
