<p align="center">
  <img src="assets/kalpak-logo.png" alt="Kalpak" width="180">
</p>

<h1 align="center">Kalpak</h1>

<p align="center">
  <strong>Fast, Multi-Core, Simple Web Framework for Crystal</strong>
</p>

<p align="center">
  <a href="https://github.com/brkmustu/kalpak"><img src="https://img.shields.io/github/stars/brkmustu/kalpak?style=flat-square&label=%20&color=gold" alt="Stars"></a>
  <img src="https://img.shields.io/badge/Crystal-1.19%2B-%23000?style=flat-square&logo=crystal" alt="Crystal">
  <a href="LICENSE"><img src="https://img.shields.io/github/license/brkmustu/kalpak?style=flat-square" alt="License"></a>
  <img src="https://img.shields.io/badge/Built%20with-Crystal-776791?style=flat-square&logo=crystal" alt="Built with Crystal">
</p>

> **Fork & Compatibility Note:** **Kalpak** is a performance-focused fork of [Kemal](https://github.com/kemalcr/kemal). To preserve drop-in compatibility with existing Kemal applications and ecosystem shards, internal module and DSL names (`require "kemal"`, `Kemal.run`, `Kemal.config`) are intentionally kept intact while core routing, allocation paths, and multi-core execution are modernized.

---

## Quick Start

1. **Create a new project**
   ```bash
   crystal init app my-app
   cd my-app
   ```

2. **Add Kalpak to `shard.yml`**
   ```yaml
   dependencies:
     kemal:
       github: brkmustu/kalpak
   ```

3. **Write your app** - replace `src/my-app.cr` with:
   ```crystal
   require "kemal"

   get "/" do
     "Hello World!"
   end

   get "/api" do |env|
     env.json({status: "ok"})
   end

   Kemal.run
   ```

4. **Install dependencies and run**
   ```bash
   shards install
   crystal run src/my-app.cr
   ```

Visit `http://localhost:3000` - done in under a minute.

### Multi-Core & Cluster Mode

Scale across CPU cores out of the box using Crystal `1.21+` `ExecutionContext::Parallel` (`:threads`) or isolated `SO_REUSEPORT` worker processes (`:processes`):

```bash
# Run with 8 SO_REUSEPORT worker processes (recommended for maximum HTTP throughput)
./my-app -w 8 --worker-mode processes

# Or use multi-threaded fiber scheduling (ExecutionContext::Parallel)
./my-app -w auto --worker-mode threads
```

Or configure directly in code:

```crystal
Kemal.config.workers = 8 # or :auto
Kemal.config.worker_mode = :processes
Kemal.run
```

> **Cluster & Security Notes:** In `:processes` mode, the `Kemal.run { |config| ... }` block executes once in the cluster master and once in each worker process — keep initialization idempotent and bind `SO_REUSEPORT` only under an isolated OS user/container.

---

## Why Kalpak?

| Problem | Solution |
|---------|----------|
| "I want C-level performance with Ruby-like syntax" | Crystal + Kalpak's lock-free hybrid router |
| "I need multi-core scaling without losing single-binary deploys" | Built-in `SO_REUSEPORT` cluster & `ExecutionContext` support |
| "I need WebSocket & SSE support out of the box" | Built-in, zero-cost fast-path when unused |
| "Building a high-throughput JSON API" | Non-chunked streaming `env.json` with `Content-Length` |
| "I want a framework that stays out of my way" | No forced ORM, no magic, strict RFC & security hardening |

---

## Key Features

- **Lock-free hybrid routing** - Method-indexed static hash tables + zero-allocation stack `RouteMatch` trie for dynamic parameters
- **Multi-core ready** - Native `SO_REUSEPORT` multi-process cluster supervisor and Crystal `1.21+` `ExecutionContext::Parallel` thread scaling
- **Allocation-conscious core** - Lazy request context storage & param parsing, sharded cache-line padded in-flight tracking, and non-raising `404`/`405` dispatch
- **Non-chunked streaming JSON** - `env.json` streams directly to the response buffer without premature chunked flushes or intermediate `String` allocations
- **Full REST & HTTP support** - All HTTP verbs (`GET`, `POST`, `PUT`, `PATCH`, `DELETE`, `OPTIONS`, `QUERY` RFC 10008) with a concise routing DSL
- **WebSocket & SSE built-in** - First-class real-time support with zero overhead on standard HTTP traffic
- **Static assets** - Efficient static file serving with `If-Range`, `ETag`, pre-compressed `.gz` negotiation, and optional startup path indexing (`cache_index`)
- **Template engine** - Built-in compile-time ECR template rendering
- **Composable middleware** - Logging, auth, rate limiting, `use "/prefix"`, `before_*` / `after_*` filters, and modular `Kemal::Router` mounting

---

## Performance

Kalpak compiles to a small native binary (`~2 MB`) with instant cold start (`<10 ms`) and scales linearly across cores via `SO_REUSEPORT`.

Measured on Linux `x86_64` (`Crystal 1.22.3`, `--release --no-debug`, `oha -z 3s -c 128`, HTTP/1.1 keep-alive):

| Endpoint | 1 Worker | 8 Threads (`ExecutionContext`) | 8 Processes (`SO_REUSEPORT`) | Latency (`p50` @ 8p) |
| :--- | ---: | ---: | ---: | ---: |
| **`GET /`** (Plaintext) | ~104K–117K req/sec | ~125K req/sec | **~420K–624K req/sec** | **0.21 ms** |
| **`GET /json`** (JSON) | ~96K req/sec | ~111K req/sec | **~350K req/sec** | **0.26 ms** |
| **`GET /users/:id`** (Dynamic param + JSON) | ~87K req/sec | ~96K req/sec | **~257K req/sec** | **0.31 ms** |
| **`POST /users/:id?expand=true`** (Body + Query + Param) | ~55K req/sec | ~101K req/sec | **~186K req/sec** | **0.46 ms** |

See the full report in [`docs/benchmarks.md`](docs/benchmarks.md), including in-process `GC.stats` allocation profiles (`+159.8 B` net framework overhead per plaintext request, `98.2%` of raw `HTTP::Server::Context` speed) and Crystal `stdlib` baselines.

---

## How Kalpak compares

| Feature | Kalpak | Sinatra | Flask | Express |
|---------|:------:|:-------:|:-----:|:-------:|
| **Performance** (req/sec) | ~104K–624K | ~5K | ~3K | ~15K |
| **Multi-core scaling** | Native (`SO_REUSEPORT` / Threads) | Process | Process | Cluster |
| **WebSocket & SSE** built-in | ✅ | - | - | - |
| **Single binary deploy** | ✅ | - | - | - |
| **JSON handling** | Streaming native | Gem | Extension | Native |
| **Type safety** | ✅ | - | - | - |
| **Concurrency** | Fibers + Multi-Core | Threads | Threads | Async |

---

## Philosophy

Kalpak aims to be a simple, fast, and reliable foundation for building production-grade web applications and APIs in Crystal.

- **Simple core, powerful building blocks** - The core is intentionally simple. Most power comes from Crystal and middleware, not hidden magic.
- **Performance without compromise** - Thin abstractions, minimal allocations, and multi-core readiness without sacrificing RFC correctness or security.
- **Minimal assumptions, maximum flexibility** - No forced ORM, template engine, or project layout. Choose your own tools.
- **Batteries within reason** - Ships with essentials (routing, middleware, templates, static files, clustering) while keeping advanced concerns in separate shards.

---

## FAQ

**Is Kalpak compatible with existing Kemal code?**

Yes. Existing `require "kemal"`, `Kemal.run`, `Kemal.config`, filters, routers, and Kemal ecosystem shards work without code changes.

**How do I enable multi-core mode?**

Pass `-w 8 --worker-mode processes` on the CLI or set `Kemal.config.workers = :auto` and `Kemal.config.worker_mode = :processes` in code. Use `:threads` when shared in-memory state across requests is required, and `:processes` (`SO_REUSEPORT`) for maximum HTTP/JSON throughput with isolated GC heaps.

**Does Kalpak support WebSocket and SSE?**

Yes, both `ws` and `sse` are built-in with no extra dependencies. When no `ws` routes are registered, `WebSocketHandler` exits in O(1) with zero allocations on HTTP traffic.

**Can I build a REST API with Kalpak?**

Yes. Use `env.json(...)` to stream JSON directly to the response buffer with proper `Content-Length` headers.

**Does Kalpak support the HTTP QUERY method?**

Yes. `QUERY` ([RFC 10008](https://www.rfc-editor.org/rfc/rfc10008)) is a safe, idempotent method that carries the query in the request body instead of the URL:

```crystal
query "/search" do |env|
  q = env.params.json["q"]? # or env.params.body for form-encoded queries
  search_products(q).to_json
end
```

`before_query` / `after_query` filters and `Kemal::Router#query` work like every other verb. A `QUERY` request that has a body but no `Content-Type` header is rejected with `400` per the RFC.

**What happens when a path exists but the request method doesn't match?**

Kalpak answers `405 Method Not Allowed` with an `Allow` header listing the methods that path does accept, per [RFC 9110 §15.5.6](https://www.rfc-editor.org/rfc/rfc9110#section-15.5.6). A path that isn't routed at all is still a `404`.

```crystal
get "/posts" do
  "posts"
end

# POST /posts  -> 405, Allow: GET, HEAD
# GET  /nope   -> 404
```

`HEAD` is included in `Allow` wherever a `GET` route exists, since Kalpak serves `HEAD` from the `GET` route. Register `error 405` to customize the body — the `Allow` header is set before your handler runs, so the handler owns the body but cannot drop the header the RFC requires.

```crystal
error 405 do |env|
  env.response.content_type = "application/json"
  {error: "Method not allowed", allow: env.response.headers["Allow"]}.to_json
end
```

A `ws` route counts as `GET`, because the WebSocket handshake is a `GET` request. It is listed without `HEAD`, and a plain `GET` on such a path — a handshake missing its `Upgrade` header — stays a `404` rather than being answered with a nonsensical `Allow: GET`.

```crystal
ws "/chat" do |socket, env|
  socket.send("hi")
end

post "/chat" do
  "post"
end

# PUT  /chat -> 405, Allow: GET, POST
# GET  /chat -> 404 (no `Upgrade` header, so not a handshake)
```

NOTE: `Kemal::InitHandler` presets `Content-Type: text/html` on every response, so an error handler returning anything else has to set the content type itself.

NOTE: Put authentication in `before_all` or in middleware rather than in a path-scoped filter like `before_get "/admin/*"`. Path-scoped filters do not run when no route matches, so a wrong-method request answers `405` with `Allow` — confirming the path exists — without ever reaching the guard.

NOTE: When `Kemal.config.always_rescue` is enabled (the default), `404` and `405` responses are dispatched directly without raising `RouteNotFound` / `MethodNotAllowed`. Custom middleware should inspect `env.response.status_code` after `call_next(env)` rather than rescuing those exceptions.

**What does a user see when a route raises?**

In the `development` environment, a page with the exception, its backtrace and source, the response headers and cookies. In every other environment — `production`, `staging`, `test`, or an unrecognized value — a static "Kemal has encountered an error" page that says nothing about the failure. The environment comes from `KEMAL_ENV` and defaults to `development`.

```crystal
# Show the development page in another environment, or never show it.
Kemal.config.show_exceptions = true
Kemal.config.show_exceptions = false
```

Register `error 500` to render your own page instead; the setting only decides between the two built-in ones.

**Can I use `before_all` in my specs?**

Yes. Top-level `before_all` and `after_all` share their names with the `describe`-level hooks of Crystal's `spec` library. Called inside a `describe` block they act as spec hooks; called anywhere else, including inside an `it` example, they register a request filter.

```crystal
describe "Users" do
  before_all { seed_users }   # the spec hook: once, before the examples

  it "lists them" do
    before_all { |env| env.set "user", "bob" }   # Request filter for this example
    get "/users" { |env| env.get("user").to_s }
    call_request_on_app(HTTP::Request.new("GET", "/users")).body.should eq("bob")
  end
end
```

**Does Kalpak work with any ORM?**

Yes. You can use any Crystal ORM or database library. No forced dependencies.

---

## Contributing

We welcome contributions! Please read our [Contributing Guide](CONTRIBUTING.md).

## Security

To report a security vulnerability, please see our [Security Policy](SECURITY.md).

---

## Maintainer & Acknowledgments

**Kalpak** is developed and maintained by [Mehmet Burak Muştu (@brkmustu)](https://github.com/brkmustu).

Kalpak is forked from [Kemal](https://github.com/kemalcr/kemal), originally created by [Serdar Doğruyol](https://github.com/sdogruyol) and its contributors, with early inspiration from Manas's [Frank](https://github.com/manastech/frank).

---

## License

MIT
