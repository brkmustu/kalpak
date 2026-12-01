# Kalpak Benchmark ve Allocation Ölçüm Düzeneği

Bu dizin, `kalpak` (Kemal) üzerinde yapılan performans iyileştirmelerini **tahmine dayalı değil, ölçülebilir şekilde** doğrulamak ve **Crystal stdlib** ile **Bun (`Bun.serve`)** referanslarına karşı kıyaslamak için hazırlanmıştır.

## İçerik

- [`alloc_profile.cr`](alloc_profile.cr) — Süreç içi (`GC.stats.total_bytes` + `Time.monotonic`) 8 senaryoluk **allocation & throughput** profili. Ağ katmanını dışarıda bırakarak Kemal'in kendi `bytes/req` ve `ns/req` maliyetini izole ölçer.
- [`server_kalpak.cr`](server_kalpak.cr) — Standart 5 endpoint'i sunan Kalpak HTTP sunucusu (`BENCH_WORKERS`, `BENCH_STATIC`, `BENCH_LOGGING` destekli).
- [`server_stdlib.cr`](server_stdlib.cr) — Aynı 5 endpoint'i saf Crystal `HTTP::Server` ile sunan teorik tavan sunucusu.
- [`server_bun.ts`](server_bun.ts) — Aynı 5 endpoint'i sıfır bağımlılıkla `Bun.serve` üzerinde sunan rakip referans sunucusu.
- [`loadgen.ts`](loadgen.ts) — Windows ve Linux/WSL'de ek araç gerektirmeden çalışan keep-alive HTTP yük üreteci (`req/sec`, `p50`, `p95`, `p99`).
- [`run.sh`](run.sh) — Tüm suite'i tek komutta derleyip çalıştıran Linux/WSL/macOS scripti.

## 1. Tam Suite'i Çalıştırma (Linux / WSL / macOS)

```bash
# Tek çekirdek baseline
bash benchmarks/run.sh

# Çok çekirdek testi (Crystal 1.21+ ExecutionContext)
BENCH_WORKERS=4 BENCH_CONCURRENCY=128 bash benchmarks/run.sh
```

Sonuçlar `bin/bench_results/` altında `.md` ve `.json` olarak saklanır.

## 2. Sadece Allocation & GC Profili (Faz 1 PR Doğrulaması)

Her Faz 1 PR'ından önce ve sonra şu komutla `bytes/req` farkını kıyaslayın:

```bash
crystal build --release --no-debug benchmarks/alloc_profile.cr -o bin/bench_alloc
./bin/bench_alloc
./bin/bench_alloc --json > bin/bench_results/baseline.json
```

Önerilen senaryo parametreleri:
- `BENCH_ITERS=100000` (varsayılan `50000`)
- `BENCH_WARMUP=10000` (varsayılan `5000`)

## 3. Windows Üzerinde Bun Referansını Test Etme

Windows'ta Crystal kurulu değilken bile `Bun.serve` referans hattını tek başına doğrulayabilirsiniz:

```powershell
$p = Start-Process bun -ArgumentList "run","benchmarks/server_bun.ts" -PassThru
try {
  Start-Sleep -Seconds 1
  bun run benchmarks/loadgen.ts --url http://127.0.0.1:3001 --concurrency 32 --duration 5
} finally {
  Stop-Process -Id $p.Id -Force
}
```
