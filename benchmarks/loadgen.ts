interface CliOptions {
  url: string;
  concurrency: number;
  durationSec: number;
  warmupSec: number;
  json: boolean;
}

interface EndpointSpec {
  name: string;
  method: "GET" | "POST";
  path: string;
  expectedStatus: number;
  body?: string;
  headers?: Record<string, string>;
}

interface EndpointResult {
  endpoint: string;
  requests: number;
  errors: number;
  rps: number;
  p50_ms: number;
  p95_ms: number;
  p99_ms: number;
}

function parseArgs(argv: string[]): CliOptions {
  const opts: CliOptions = {
    url: "http://127.0.0.1:3000",
    concurrency: 32,
    durationSec: 5,
    warmupSec: 1,
    json: false,
  };

  for (let i = 0; i < argv.length; i++) {
    const arg = argv[i];
    if (arg === "--url" && argv[i + 1]) {
      opts.url = argv[++i].replace(/\/+$/, "");
    } else if (arg === "--concurrency" && argv[i + 1]) {
      opts.concurrency = Math.max(1, Number(argv[++i]) || 32);
    } else if (arg === "--duration" && argv[i + 1]) {
      opts.durationSec = Math.max(1, Number(argv[++i]) || 5);
    } else if (arg === "--warmup" && argv[i + 1]) {
      opts.warmupSec = Math.max(0, Number(argv[++i]) || 0);
    } else if (arg === "--json") {
      opts.json = true;
    }
  }
  return opts;
}

function percentile(sorted: number[], p: number): number {
  if (sorted.length === 0) return 0;
  const idx = Math.min(sorted.length - 1, Math.floor((p / 100) * sorted.length));
  return Number(sorted[idx].toFixed(3));
}

async function runPhase(
  baseUrl: string,
  spec: EndpointSpec,
  concurrency: number,
  durationMs: number,
  collectLatencies: boolean,
): Promise<{ requests: number; errors: number; latenciesMs: number[]; elapsedMs: number }> {
  const targetUrl = `${baseUrl}${spec.path}`;
  const endAt = performance.now() + durationMs;
  const startAt = performance.now();
  let requests = 0;
  let errors = 0;
  const latenciesMs: number[] = [];

  const workers = Array.from({ length: concurrency }, async () => {
    const init: RequestInit = {
      method: spec.method,
      headers: {
        Connection: "keep-alive",
        ...(spec.headers ?? {}),
      },
      body: spec.body,
    };

    while (performance.now() < endAt) {
      const t0 = collectLatencies ? performance.now() : 0;
      try {
        const res = await fetch(targetUrl, init);
        await res.arrayBuffer();
        if (res.status === spec.expectedStatus) {
          requests++;
        } else {
          errors++;
        }
      } catch {
        errors++;
      }
      if (collectLatencies) {
        latenciesMs.push(performance.now() - t0);
      }
    }
  });

  await Promise.all(workers);
  const elapsedMs = Math.max(1, performance.now() - startAt);
  return { requests, errors, latenciesMs, elapsedMs };
}

async function main() {
  const opts = parseArgs(Bun.argv.slice(2));
  const endpoints: EndpointSpec[] = [
    { name: "GET /", method: "GET", path: "/", expectedStatus: 200 },
    { name: "GET /json", method: "GET", path: "/json", expectedStatus: 200 },
    { name: "GET /users/42", method: "GET", path: "/users/42", expectedStatus: 200 },
    {
      name: "POST /users/42?expand=true",
      method: "POST",
      path: "/users/42?expand=true",
      expectedStatus: 200,
      headers: { "Content-Type": "application/json" },
      body: JSON.stringify({ name: "kalpak" }),
    },
    { name: "GET /not-found", method: "GET", path: "/not-found", expectedStatus: 404 },
  ];

  const results: EndpointResult[] = [];

  for (const spec of endpoints) {
    if (opts.warmupSec > 0) {
      await runPhase(opts.url, spec, opts.concurrency, opts.warmupSec * 1000, false);
    }

    const run = await runPhase(opts.url, spec, opts.concurrency, opts.durationSec * 1000, true);
    run.latenciesMs.sort((a, b) => a - b);

    const rps = Number(((run.requests / run.elapsedMs) * 1000).toFixed(1));
    results.push({
      endpoint: spec.name,
      requests: run.requests,
      errors: run.errors,
      rps,
      p50_ms: percentile(run.latenciesMs, 50),
      p95_ms: percentile(run.latenciesMs, 95),
      p99_ms: percentile(run.latenciesMs, 99),
    });
  }

  if (opts.json) {
    console.log(
      JSON.stringify(
        {
          url: opts.url,
          concurrency: opts.concurrency,
          duration_sec: opts.durationSec,
          warmup_sec: opts.warmupSec,
          results,
        },
        null,
        2,
      ),
    );
    return;
  }

  console.log(`# HTTP Load Benchmark (${opts.url}, c=${opts.concurrency}, d=${opts.durationSec}s)`);
  console.log("");
  console.log("| Endpoint | req/sec | Requests | Errors | p50 (ms) | p95 (ms) | p99 (ms) |");
  console.log("| :--- | ---: | ---: | ---: | ---: | ---: | ---: |");
  for (const row of results) {
    console.log(
      `| \`${row.endpoint}\` | ${row.rps} | ${row.requests} | ${row.errors} | ${row.p50_ms} | ${row.p95_ms} | ${row.p99_ms} |`,
    );
  }
}

await main();
