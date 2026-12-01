require "http/server"
require "json"

struct MessagePayload
  include JSON::Serializable

  getter message : String

  def initialize(@message : String)
  end
end

struct UserIdPayload
  include JSON::Serializable

  getter id : String

  def initialize(@id : String)
  end
end

struct UserPostPayload
  include JSON::Serializable

  getter id : String
  getter expand : String
  getter name : String

  def initialize(@id : String, @expand : String, @name : String)
  end
end

struct PostNameInput
  include JSON::Serializable

  getter name : String?
end

class NoFlushIO < IO
  def initialize(@io : IO)
  end

  def read(slice : Bytes) : Int32
    raise NotImplementedError.new("read")
  end

  def write(slice : Bytes) : Nil
    @io.write(slice)
  end

  def flush : Nil
  end
end

port = ENV["PORT"]?.try(&.to_i?) || 3002
workers = ENV["BENCH_WORKERS"]?.try(&.to_i?) || 1
worker_mode = ENV["BENCH_WORKER_MODE"]? || "threads"
is_worker = ENV.has_key?("STDLIB_CLUSTER_WORKER")

if worker_mode == "processes" && workers > 1 && !is_worker
  executable = Process.executable_path || abort "Missing executable path"
  children = Array(Process).new(workers)
  Process.on_terminate do
    children.each { |c| c.signal(Signal::TERM) rescue nil }
    exit
  end
  workers.times do |i|
    children << Process.new(
      executable,
      env: {"STDLIB_CLUSTER_WORKER" => (i + 1).to_s},
      input: Process::Redirect::Inherit,
      output: Process::Redirect::Inherit,
      error: Process::Redirect::Inherit,
    )
  end
  puts "[stdlib] cluster master spawned #{workers} workers on http://127.0.0.1:#{port}"
  STDOUT.flush
  children.each &.wait
  exit 0
end

{% if compare_versions(Crystal::VERSION, "1.21.0") >= 0 %}
  if worker_mode == "threads" && workers > 1
    Fiber::ExecutionContext.default.resize(workers)
  end
{% end %}

server = HTTP::Server.new do |context|
  req = context.request
  res = context.response
  path = req.path
  method = req.method

  if method == "GET" && path == "/"
    res.content_type = "text/plain"
    res << "Hello, World!"
  elsif method == "GET" && path == "/json"
    res.content_type = "application/json"
    MessagePayload.new("Hello, World!").to_json(NoFlushIO.new(res))
  elsif method == "GET" && path.starts_with?("/users/")
    id = path[7..]
    if id.empty? || id.includes?('/')
      res.status_code = 404
      res.content_type = "text/plain"
      res << "Not Found"
    else
      res.content_type = "application/json"
      UserIdPayload.new(id).to_json(NoFlushIO.new(res))
    end
  elsif method == "POST" && path.starts_with?("/users/")
    id = path[7..]
    if id.empty? || id.includes?('/')
      res.status_code = 404
      res.content_type = "text/plain"
      res << "Not Found"
    else
      expand = req.query_params["expand"]? || ""
      name = ""
      if body = req.body
        parsed = PostNameInput.from_json(body)
        name = parsed.name || ""
      end
      res.content_type = "application/json"
      UserPostPayload.new(id, expand, name).to_json(NoFlushIO.new(res))
    end
  else
    res.status_code = 404
    res.content_type = "text/plain"
    res << "Not Found"
  end
end

address = server.bind_tcp("127.0.0.1", port, reuse_port: is_worker || worker_mode == "processes")
puts "[stdlib] listening on http://#{address}"
STDOUT.flush
server.listen
