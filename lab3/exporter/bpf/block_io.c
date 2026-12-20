/* Счётчики блочного I/O: число запросов, байты и гистограмма задержек
 * (от block_rq_issue до block_rq_complete), в разрезе устройства и операции. */
#include <u/linux/ptrace.h>

struct req_key_t {
    u32 dev;
    u64 sector;
};

struct io_key_t {
    u32 dev;
    u8 op; /* первый символ rwbs: R/W/D/F/N/A */
};

struct lat_key_t {
    u64 slot; /* log2 от задержки в микросекундах */
};

BPF_HASH(req_start, struct req_key_t, u64, 65536);
BPF_HASH(io_count, struct io_key_t, u64);
BPF_HASH(io_bytes, struct io_key_t, u64);
BPF_HASH(io_latency, struct lat_key_t, u64);

TRACEPOINT_PROBE(block, block_rq_issue) {
    struct req_key_t key = {};
    key.dev = args->dev;
    key.sector = args->sector;
    u64 ts = bpf_ktime_get_ns();
    req_start.update(&key, &ts);
    return 0;
}

TRACEPOINT_PROBE(block, block_rq_complete) {
    struct req_key_t rkey = {};
    rkey.dev = args->dev;
    rkey.sector = args->sector;
    u64 *tsp = req_start.lookup(&rkey);
    if (!tsp)
        return 0;
    u64 delta_ns = bpf_ktime_get_ns() - *tsp;
    req_start.delete(&rkey);

    struct io_key_t ikey = {};
    ikey.dev = args->dev;
    ikey.op = (u8)args->rwbs[0];

    u64 zero = 0, *val;
    val = io_count.lookup_or_try_init(&ikey, &zero);
    if (val)
        __sync_fetch_and_add(val, 1);

    u64 bytes = (u64)args->nr_sector * 512;
    val = io_bytes.lookup_or_try_init(&ikey, &zero);
    if (val)
        __sync_fetch_and_add(val, bytes);

    struct lat_key_t lkey = {};
    lkey.slot = bpf_log2l(delta_ns / 1000);
    val = io_latency.lookup_or_try_init(&lkey, &zero);
    if (val)
        __sync_fetch_and_add(val, 1);
    return 0;
}
