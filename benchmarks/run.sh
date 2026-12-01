#!/usr/bin/env bash
set -euo pipefail

ROOT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
cd "$ROOT_DIR"

CONCURRENCY="${BENCH_CONCURRENCY:-64}"
DURATION="${BENCH_DURATION:-5}"
WARMUP="${BENCH_WARMUP:-1}"
WORKERS="${BENCH_WORKERS:-1}"

mkdir -p bin bin/bench_results
STAMP="$(date +%Y%m%d_%H%M%S)"
SERVER_PID=""

cleanup() {
  if [[ -n "$SERVER_PID" ]] && kill -0 "$SERVER_PID" 2>/dev/null; then
    kill "$SERVER_PID" 2>/dev/null || true
    wait "$SERVER_PID" 2>/dev/null || true
  fi
}
trap cleanup EXIT

if ! command -v crystal >/dev/null 2>&1; then
  echo "Hata: 'crystal' PATH uzerinde bulunamadi. Lutfen Crystal >= 1.12 kurulu Linux/WSL/macOS ortaminda calistirin." >&2
  exit 1
fi

if [[ ! -d lib ]] && command -v shards >/dev/null 2>&1; then
  echo "[1/4] shards install..."
  shards install
fi

echo "[2/4] Release binary'ler derleniyor..."
crystal build --release --no-debug benchmarks/alloc_profile.cr -o bin/bench_alloc
crystal build --release --no-debug benchmarks/server_stdlib.cr -o bin/bench_stdlib
crystal build --release --no-debug benchmarks/server_kalpak.cr -o bin/bench_kalpak

echo "[3/4] In-process allocation & GC profili calistiriliyor..."
./bin/bench_alloc | tee "bin/bench_results/alloc_${STAMP}.md"
./bin/bench_alloc --json > "bin/bench_results/alloc_${STAMP}.json"

run_http_target() {
  local name="$1"
  local port="$2"
  shift 2

  echo ""
  echo "=== Hedef: $name (port=$port, workers=$WORKERS) ==="
  PORT="$port" BENCH_WORKERS="$WORKERS" "$@" > "bin/bench_results/${name}_${STAMP}.log" 2>&1 &
  SERVER_PID=$!

  local ready=0
  for _ in $(seq 1 50); do
    if curl -sf "http://127.0.0.1:${port}/" >/dev/null 2>&1; then
      ready=1
      break
    fi
    sleep 0.1
  done

  if [[ "$ready" -ne 1 ]]; then
    echo "Hata: $name ayaga kalkmadi. Log: bin/bench_results/${name}_${STAMP}.log" >&2
    cleanup
    SERVER_PID=""
    return 1
  fi

  if command -v oha >/dev/null 2>&1; then
    echo "-- oha: GET / --"
    oha -z "${DURATION}s" -c "$CONCURRENCY" --no-tui "http://127.0.0.1:${port}/"
    echo "-- oha: GET /json --"
    oha -z "${DURATION}s" -c "$CONCURRENCY" --no-tui "http://127.0.0.1:${port}/json"
    echo "-- oha: GET /users/42 --"
    oha -z "${DURATION}s" -c "$CONCURRENCY" --no-tui "http://127.0.0.1:${port}/users/42"
  elif command -v bun >/dev/null 2>&1; then
    bun run benchmarks/loadgen.ts \
      --url "http://127.0.0.1:${port}" \
      --concurrency "$CONCURRENCY" \
      --duration "$DURATION" \
      --warmup "$WARMUP" | tee "bin/bench_results/${name}_${STAMP}.md"
  else
    echo "Uyari: 'oha' veya 'bun' bulunamadigi icin HTTP yuk testi atlandi."
  fi

  cleanup
  SERVER_PID=""
}

echo "[4/4] Canli HTTP benchmark'lari basliyor..."
run_http_target "crystal_stdlib" 39102 ./bin/bench_stdlib
run_http_target "kalpak_api" 39100 ./bin/bench_kalpak

if command -v bun >/dev/null 2>&1; then
  run_http_target "bun_serve" 39101 bun run benchmarks/server_bun.ts
fi

echo ""
echo "Sonuclar kaydedildi: bin/bench_results/*_${STAMP}.*"
