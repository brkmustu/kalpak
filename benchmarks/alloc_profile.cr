require "json"
require "../src/kemal"

struct BenchMessage
  include JSON::Serializable

  getter message : String

  def initialize(@message : String)
  end
end

struct BenchResult
  include JSON::Serializable

  getter scenario : String
  getter iterations : Int32
  getter elapsed_ms : Float64
  getter ops_per_sec : Float64
  getter ns_per_req : Float64
  getter total_bytes_allocated : UInt64
  getter bytes_per_req : Float64
  getter heap_size_mb : Float64

  def initialize(
    @scenario : String,
    @iterations : Int32,
    @elapsed_ms : Float64,
    @ops_per_sec : Float64,
    @ns_per_req : Float64,
    @total_bytes_allocated : UInt64,
    @bytes_per_req : Float64,
    @heap_size_mb : Float64,
  )
  end
end

class NullSinkIO < IO
  def read(slice : Bytes) : Int32
    0
  end

  def write(slice : Bytes) : Nil
  end
end

def reset_kemal! : Nil
  Kemal.config.clear
  Kemal::FilterHandler::INSTANCE.tree = Radix::Tree(Array(Kemal::FilterHandler::FilterBlock)).new
  Kemal::RouteHandler::INSTANCE.routes = Radix::Tree(Kemal::Route).new
  Kemal::RouteHandler::INSTANCE.cached_routes = Kemal::LRUCache(String, Radix::Result(Kemal::Route)).new(Kemal.config.max_route_cache_size)
  Kemal::WebSocketHandler::INSTANCE.routes = Radix::Tree(Kemal::WebSocket).new
end

def build_chain : HTTP::Handler
  Kemal.config.setup
  handlers = Kemal.config.handlers
  raise "Kemal handler chain is empty" if handlers.empty?

  0.upto(handlers.size - 2) do |i|
    handlers[i].next = handlers[i + 1]
  end
  handlers.last.next = nil
  handlers.first
end

def measure_scenario(name : String, warmup : Int32, iterations : Int32, &block : NullSinkIO ->) : BenchResult
  sink = NullSinkIO.new

  warmup.times do
    block.call(sink)
  end

  GC.collect
  before_stats = GC.stats
  start_time = Time.monotonic

  iterations.times do
    block.call(sink)
  end

  elapsed = Time.monotonic - start_time
  after_stats = GC.stats

  total_bytes = after_stats.total_bytes >= before_stats.total_bytes ? after_stats.total_bytes - before_stats.total_bytes : 0_u64
  elapsed_ns = elapsed.total_nanoseconds
  elapsed_ms = elapsed.total_milliseconds
  ops_per_sec = elapsed.total_seconds > 0 ? iterations / elapsed.total_seconds : 0.0
  ns_per_req = elapsed_ns / iterations
  bytes_per_req = total_bytes.to_f64 / iterations
  heap_size_mb = after_stats.heap_size.to_f64 / (1024.0 * 1024.0)

  BenchResult.new(
    scenario: name,
    iterations: iterations,
    elapsed_ms: elapsed_ms.round(2),
    ops_per_sec: ops_per_sec.round(1),
    ns_per_req: ns_per_req.round(1),
    total_bytes_allocated: total_bytes,
    bytes_per_req: bytes_per_req.round(1),
    heap_size_mb: heap_size_mb.round(2),
  )
end

iterations = (ENV["BENCH_ITERS"]? || "50000").to_i
warmup = (ENV["BENCH_WARMUP"]? || "5000").to_i
json_mode = ARGV.includes?("--json")

results = [] of BenchResult

# 1. Raw Crystal HTTP::Server::Context ceiling (zero Kemal middleware)
results << measure_scenario("stdlib_plaintext", warmup, iterations) do |sink|
  request = HTTP::Request.new("GET", "/")
  response = HTTP::Server::Response.new(sink)
  context = HTTP::Server::Context.new(request, response)
  context.response.content_type = "text/plain"
  context.response << "Hello, World!"
  response.close
end

# 2. Kemal default stack (serve_static enabled, logging disabled for fair CPU measure)
reset_kemal!
Kemal.config.env = "production"
Kemal.config.logging = false
get "/" do |env|
  env.response.content_type = "text/plain"
  "Hello, World!"
end
chain = build_chain
results << measure_scenario("kemal_default_plaintext", warmup, iterations) do |sink|
  request = HTTP::Request.new("GET", "/")
  response = HTTP::Server::Response.new(sink)
  context = HTTP::Server::Context.new(request, response)
  chain.call(context)
  response.close
end

# 3. Kemal API plaintext (serve_static false, logging false)
reset_kemal!
Kemal.config.env = "production"
Kemal.config.logging = false
Kemal.config.serve_static = false
get "/" do |env|
  env.response.content_type = "text/plain"
  "Hello, World!"
end
chain = build_chain
results << measure_scenario("kemal_api_plaintext", warmup, iterations) do |sink|
  request = HTTP::Request.new("GET", "/")
  response = HTTP::Server::Response.new(sink)
  context = HTTP::Server::Context.new(request, response)
  chain.call(context)
  response.close
end

# 4. Kemal API JSON via env.json
reset_kemal!
Kemal.config.env = "production"
Kemal.config.logging = false
Kemal.config.serve_static = false
get "/json" do |env|
  env.json(BenchMessage.new("Hello, World!"))
end
chain = build_chain
results << measure_scenario("kemal_api_json", warmup, iterations) do |sink|
  request = HTTP::Request.new("GET", "/json")
  response = HTTP::Server::Response.new(sink)
  context = HTTP::Server::Context.new(request, response)
  chain.call(context)
  response.close
end

# 5. Kemal dynamic route param (/users/:id)
reset_kemal!
Kemal.config.env = "production"
Kemal.config.logging = false
Kemal.config.serve_static = false
get "/users/:id" do |env|
  env.params.url["id"]
end
chain = build_chain
results << measure_scenario("kemal_api_param", warmup, iterations) do |sink|
  request = HTTP::Request.new("GET", "/users/42")
  response = HTTP::Server::Response.new(sink)
  context = HTTP::Server::Context.new(request, response)
  chain.call(context)
  response.close
end

# 6. Kemal POST with URL param + query + JSON body
reset_kemal!
Kemal.config.env = "production"
Kemal.config.logging = false
Kemal.config.serve_static = false
post "/users/:id" do |env|
  id = env.params.url["id"]
  expand = env.params.query["expand"]? || ""
  name = env.params.json["name"]?.try(&.to_s) || ""
  env.json({id: id, expand: expand, name: name})
end
chain = build_chain
post_body_bytes = %({"name":"kalpak"}).to_slice
post_headers = HTTP::Headers{"Content-Type" => "application/json", "Content-Length" => post_body_bytes.size.to_s}
results << measure_scenario("kemal_api_post_json", warmup, iterations) do |sink|
  request = HTTP::Request.new("POST", "/users/42?expand=true", headers: post_headers.dup, body: IO::Memory.new(post_body_bytes))
  response = HTTP::Server::Response.new(sink)
  context = HTTP::Server::Context.new(request, response)
  chain.call(context)
  response.close
end

# 7. Kemal 404 Not Found path
reset_kemal!
Kemal.config.env = "production"
Kemal.config.logging = false
Kemal.config.serve_static = false
get "/" { "ok" }
chain = build_chain
results << measure_scenario("kemal_api_404", warmup, iterations) do |sink|
  request = HTTP::Request.new("GET", "/does-not-exist")
  response = HTTP::Server::Response.new(sink)
  context = HTTP::Server::Context.new(request, response)
  chain.call(context)
  response.close
end

# 8. Kemal 405 Method Not Allowed path
reset_kemal!
Kemal.config.env = "production"
Kemal.config.logging = false
Kemal.config.serve_static = false
get "/" { "ok" }
chain = build_chain
results << measure_scenario("kemal_api_405", warmup, iterations) do |sink|
  request = HTTP::Request.new("POST", "/")
  response = HTTP::Server::Response.new(sink)
  context = HTTP::Server::Context.new(request, response)
  chain.call(context)
  response.close
end

# 9. Kemal API with global before_all and after_all filters
reset_kemal!
Kemal.config.env = "production"
Kemal.config.logging = false
Kemal.config.serve_static = false
before_all do |env|
  env.response.headers["X-Filter"] = "1"
end
after_all do |_env|
end
get "/" do |env|
  env.response.content_type = "text/plain"
  "Hello, World!"
end
chain = build_chain
results << measure_scenario("kemal_api_with_filters", warmup, iterations) do |sink|
  request = HTTP::Request.new("GET", "/")
  response = HTTP::Server::Response.new(sink)
  context = HTTP::Server::Context.new(request, response)
  chain.call(context)
  response.close
end

if json_mode
  puts({
    crystal_version: Crystal::VERSION,
    iterations:      iterations,
    warmup:          warmup,
    results:         results,
  }.to_json)
else
  stdlib_ops = results.first.ops_per_sec
  puts "# Kalpak In-Process Allocation & Throughput Profile"
  puts "Crystal: #{Crystal::VERSION} | Iterations: #{iterations} | Warmup: #{warmup}"
  puts ""
  puts "| Scenario | ops/sec | ns/req | bytes/req | Heap (MB) | vs stdlib |"
  puts "| :--- | ---: | ---: | ---: | ---: | ---: |"
  results.each do |res|
    ratio = stdlib_ops > 0 ? ((res.ops_per_sec / stdlib_ops) * 100.0).round(1) : 0.0
    puts "| `#{res.scenario}` | #{res.ops_per_sec} | #{res.ns_per_req} | #{res.bytes_per_req} | #{res.heap_size_mb} | #{ratio}% |"
  end
end
