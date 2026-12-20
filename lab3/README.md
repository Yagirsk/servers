# Лабораторная: eBPF-счётчики → Prometheus → Grafana

Вариант задания: **кастомный клиент** (eBPF-программы на BCC + свой
Prometheus-экспортёр на Python). **Prometheus и Grafana — в Docker**,
счётчики снимаются **с хоста** (экспортёр крутится на хосте, Prometheus
скрейпит его через `host.docker.internal` / `host-gateway`).


## Состав

| Файл | Назначение |
|---|---|
| `exporter/bpf/syscalls.c` | eBPF: счётчики syscall по имени и по процессу (tracepoint `raw_syscalls:sys_enter`) |
| `exporter/bpf/block_io.c` | eBPF: IOPS, байты и log2-гистограмма задержек блочного I/O (`block_rq_issue`/`block_rq_complete`) |
| `exporter/bpf/tcp_connect.c` | eBPF: исходящие TCP-соединения по процессам (kprobe `tcp_v4_connect`/`tcp_v6_connect`) |
| `exporter/exporter.py` | Кастомный клиент: читает BCC-мапы и отдаёт их как Prometheus-метрики на `:9435` |
| `docker-compose.yml` | Prometheus + Grafana в Docker |
| `prometheus/prometheus.yml` | Скрейп экспортёра на хосте каждые 5 с |
| `grafana/provisioning/…` | Datasource и дашборд «eBPF Counters» подключаются автоматически |

## Метрики

- `ebpf_syscalls_total{syscall}` — системные вызовы по имени syscall;
- `ebpf_process_syscalls_total{comm}` — системные вызовы по имени процесса;
- `ebpf_block_io_total{device,op}` — завершённые запросы блочного I/O;
- `ebpf_block_io_bytes_total{device,op}` — байты блочного I/O;
- `ebpf_block_io_latency_seconds_bucket{le}` — гистограмма задержек I/O (log2-бакеты, от мкс);
- `ebpf_tcp_connects_total{comm}` — исходящие TCP-соединения по процессам.

## Требования

- Linux-хост с ядром 5.x/6.x (Ubuntu 22.04/24.04 подходит), root-доступ;
- Docker + плагин compose;
- BCC и заголовки текущего ядра (BCC компилирует программы под ядро при запуске,
  BTF/CO-RE не нужен).

## Запуск

1. Установить зависимости на хосте:

   ```bash
   sudo apt update
   sudo apt install -y python3-bpfcc bpfcc-tools linux-headers-$(uname -r) python3-prometheusclient
   # либо вместо python3-prometheusclient: pip3 install -r exporter/requirements.txt
   ```

2. Запустить экспортёр на хосте (нужен root для загрузки eBPF):

   ```bash
   sudo python3 exporter/exporter.py --port 9435
   ```

   Проверка: `curl -s http://localhost:9435/metrics | grep ebpf_`

3. Поднять Prometheus и Grafana:

   ```bash
   docker compose up -d
   ```

4. Открыть Grafana: <http://localhost:3000> (логин `admin`, пароль `admin`).
   Дашборд **eBPF Counters** уже подключён provisioning'ом и обновляется каждые 5 с.
   Prometheus: <http://localhost:9090/targets> — таргет `ebpf-host` должен быть `UP`.

## Как нагрузить счётчики

```bash
# syscall + процессы
stress-ng --syscall 4 -t 30s        # или: find / -xdev > /dev/null

# блочный I/O (задержка видна на heatmap)
dd if=/dev/zero of=/tmp/test bs=1M count=1024 oflag=direct conv=fsync

# TCP-соединения
for i in $(seq 1 50); do curl -s -o /dev/null https://example.com; done
```

## Дашборд

- 4 stat-панели: syscall/с, IOPS, байт/с, TCP-соединения/с;
- топ-10 syscall и топ-10 процессов по syscall;
- IOPS и пропускная способность блочного I/O по устройствам/операциям;
- heatmap задержек блочного I/O (из Prometheus-гистограммы);
- TCP-соединения по процессам.

## Troubleshooting

- **`Unable to find kernel headers`** — поставьте `linux-headers-$(uname -r)`;
  на нестандартном ядре нужны его исходники/заголовки.
- **Таргет `DOWN`** — экспортёр запущен? Порт 9435 не закрыт фаерволом?
  Prometheus должен резолвить `host.docker.internal` (в compose задан
  `extra_hosts: host-gateway`; нужен Docker ≥ 20.10).
- **`tcp_v6_connect недоступен`** — нормально, если IPv6 в ядре выключен;
  экспортёр продолжит работать с IPv4.
- **Пустой block I/O** — на хосте нет дисковой активности; сгенерируйте её через `dd`.
- Дашборд не появился — смотрите логи Grafana: `docker logs ebpf-grafana`
  (ошибки provisioning выводятся при старте).
