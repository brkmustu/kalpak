# Kalpak Benchmarks & Allocation Profile

This report documents the measured throughput, latency percentiles, and per-request heap allocation profile of **Kalpak** after Phase 1 (lock-free hybrid router, allocation diet, non-chunked streaming `env.json`, non-raising `404`/`405` dispatch) and Phase 2 (`ExecutionContext::Parallel` and `SO_REUSEPORT` multi-process cluster scaling).

---

## 1. Test Environment & Methodology

- **Compiler / Runtime:** `Crystal 1.22.3` (`LLVM 23.1.5`, `--release --no-debug`)
- **Platform:** Linux `x86_64` (WSL2), 20 logical CPUs visible to Linux
- **Live HTTP Load Generator:** [`oha 1.17.0`](https://github.com/hatoo/oha), HTTP/1.1 keep-alive, `-z 3s -c 128 --no-tui`
- **In-Process Allocation Profiler:** [`benchmarks/alloc_profile.cr`](../benchmarks/alloc_profile.cr), `50,000` measured iterations after `5,000` warmup iterations (`GC.collect` before each scenario, measuring `GC.stats.total_bytes` delta and `Time.monotonic`)
- **Servers Compared:**
  - **Kalpak (`benchmarks/server_kalpak.cr`):** Full default middleware stack (`InitHandler`, `HeadRequestHandler`, `ExceptionHandler`, `StaticFileHandler`, `WebSocketHandler`, `RouteHandler`), `env = "production"`, `logging = false`, `serve_static = false`
  - **Crystal `stdlib` (`benchmarks/server_stdlib.cr`):** Bare `HTTP::Server` handler with identical 4 routes and `NoFlushIO` JSON serialization (theoretical Crystal stdlib ceiling)

---

## 2. Live Multi-Core HTTP Benchmark Matrix (`oha`)

All runs executed locally over Linux loopback (`127.0.0.1`) with 128 concurrent keep-alive connections for 3 seconds per endpoint:

| Target / Mode | `GET /` (`req/s` \| `p50` \| `p99`) | `GET /json` (`req/s` \| `p50` \| `p99`) | `GET /users/42` (`req/s` \| `p50`) | `POST /users/42?expand=true` (`req/s` \| `p50`) |
| :--- | :--- | :--- | :--- | :--- |
| **`kalpak` (1 worker)** | `104,300` \| 1.12 ms \| 2.61 ms *(peak `117,070`)* | **`95,975`** \| 1.26 ms \| 2.84 ms | `86,755` \| 1.31 ms | `55,097` \| 2.00 ms |
| **`kalpak` (8 threads — `ExecutionContext`)** | `125,392` \| 1.08 ms \| 2.89 ms | `110,547` \| 1.19 ms \| 2.96 ms | `96,241` \| 1.32 ms | `100,501` \| 0.82 ms |
| **`kalpak` (4 processes — `SO_REUSEPORT`)** | `370,293` \| 0.27 ms \| 2.10 ms *(peak `445,441`)* | **`308,239`** \| 0.32 ms \| 2.26 ms | `219,602` \| 0.43 ms | `123,219` \| 0.67 ms |
| **`kalpak` (8 processes — `SO_REUSEPORT`)** | **`419,890`** \| 0.21 ms \| 2.12 ms *(peak `623,792`)* | **`350,072`** \| 0.26 ms \| 2.33 ms | **`256,505`** \| 0.31 ms | **`185,899`** \| 0.46 ms |
| `stdlib` (1 worker) | `83,518` \| 1.40 ms \| 3.58 ms | `73,988` \| 1.54 ms \| 3.93 ms | `67,636` \| 1.64 ms | `43,210` \| 2.41 ms |
| `stdlib` (8 processes — `SO_REUSEPORT`) | `310,624` \| 0.27 ms \| 2.67 ms | `66,967` \| 0.28 ms \| 32.95 ms | `286,409` \| 0.27 ms | `248,998` \| 0.35 ms |

> Raw `oha` outputs are archived in `bin/bench_results/phase2_oha.txt` (generated locally during benchmarking).

---

## 3. In-Process Allocation & GC Profile (`alloc_profile.cr`)

> Note: Every iteration constructs a fresh `HTTP::Server::Response`, whose `IO::Buffered` output buffer allocates ~33.9 KB as a fixed stdlib baseline. Subtracting that baseline isolates the net per-request memory overhead of the framework layer itself.

| Scenario | Baseline (`ops/s` \| Net Overhead) | Phase 1 Final (`ops/s` \| `ns/req` \| Net Overhead \| vs stdlib) | Net Improvement |
| :--- | :--- | :--- | :--- |
| `stdlib_plaintext` | 21,252 \| — | **24,998 \| 40,004 ns \| — \| `100.0%`** | Reference ceiling |
| **`kemal_default_plaintext`** | 5,831 \| +592.5 B | **24,548 \| 40,737 ns \| +159.8 B \| `98.2%`** | **4.2x faster, -73.0% net alloc** |
| **`kemal_api_plaintext`** | 21,645 \| +336.0 B | **24,552 \| 40,730 ns \| +159.9 B \| `98.2%`** | **-52.4% net alloc** |
| **`kemal_api_json`** | 19,527 \| +783.9 B | **24,106 \| 41,483 ns \| +415.8 B \| `96.4%`** | **-47.0% net alloc** |
| **`kemal_api_param`** | 19,620 \| +944.0 B | **24,243 \| 41,250 ns \| +575.8 B \| `97.0%`** | **-39.0% net alloc** |
| **`kemal_api_post_json`** | 14,349 \| +3,760.1 B | **22,775 \| 43,908 ns \| +3,263.9 B \| `91.1%`** | **+58.7% throughput** |
| **`kemal_api_404`** | 13,499 \| +1,376.0 B | **21,942 \| 45,575 ns \| +208.1 B \| `87.8%`** | **+62.5% faster, -84.9% net alloc** |
| **`kemal_api_405`** | 13,926 \| +1,248.0 B | **19,890 \| 50,277 ns \| +303.9 B \| `79.6%`** | **+42.8% faster, -75.6% net alloc** |
| `kemal_api_with_filters` | — | **21,372 \| 46,791 ns \| +207.9 B \| `85.5%`** | `FilterKey` = 0 B heap alloc |

---

## 4. Key Engineering Findings

### 1. Why `SO_REUSEPORT` Outscales `ExecutionContext::Parallel` on HTTP Workloads
- Crystal `1.21+` enables multi-threaded fiber scheduling via `Fiber::ExecutionContext.default.resize(N)`. While this helps CPU-bound endpoints (`POST /users/:id` JSON parsing jumped from `55k` to `100.5k req/sec`), Boehm GC's shared heap lock limits `GET /` scaling at `~125k req/sec` across 8 threads.
- Switching to `worker_mode = :processes` (`SO_REUSEPORT`) gives every worker an **isolated Boehm GC heap**, eliminating cross-thread GC contention and scaling `GET /` to **`419,890–623,792 req/sec`** and `GET /json` to **`350,072 req/sec`** (`p50: 0.26 ms`).

### 2. The `JSON::Builder#end_document -> flush` Discovery (~119x JSON Speedup)
- During initial live `oha` runs, `GET /json` stalled at **`2,927 req/sec` (`p50: 44.0 ms`)** on both Kalpak and `HTTP::Server`.
- Root cause: Crystal stdlib's `JSON::Builder#end_document` calls `@io.flush`. When streaming directly to `HTTP::Server::Response`, that premature flush forced **`Transfer-Encoding: chunked`** instead of `Content-Length` and emitted headers + body + terminating `0\r\n\r\n` chunk in separate `send()` calls without `TCP_NODELAY`, triggering a 44 ms TCP Nagle + Delayed-ACK stall per request.
- Wrapping `@response` in `HTTP::Server::Context::NoFlushIO` inside `env.json` suppresses the premature flush while keeping **zero intermediate `String` allocation**, restoring `Content-Length` responses, preserving `discard_unsent_body`, and lifting `GET /json` from `2,927` to **`350,072 req/sec`**.

---

## 5. Reproducibility

See [`benchmarks/README.md`](../benchmarks/README.md) for instructions on running:
- [`benchmarks/alloc_profile.cr`](../benchmarks/alloc_profile.cr)
- [`benchmarks/server_kalpak.cr`](../benchmarks/server_kalpak.cr)
- [`benchmarks/server_stdlib.cr`](../benchmarks/server_stdlib.cr)
- [`benchmarks/server_bun.ts`](../benchmarks/server_bun.ts)
- [`benchmarks/run.sh`](../benchmarks/run.sh)
