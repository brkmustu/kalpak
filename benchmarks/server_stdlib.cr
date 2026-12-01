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

{% if compare_versions(Crystal::VERSION, "1.21.0") >= 0 %}
  if workers = ENV["BENCH_WORKERS"]?.try(&.to_i?)
    Fiber::ExecutionContext.default.resize(workers) if workers > 0
  end
{% end %}

port = ENV["PORT"]?.try(&.to_i?) || 3002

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
    MessagePayload.new("Hello, World!").to_json(res)
  elsif method == "GET" && path.starts_with?("/users/")
    id = path[7..]
    if id.empty? || id.includes?('/')
      res.status_code = 404
      res.content_type = "text/plain"
      res << "Not Found"
    else
      res.content_type = "application/json"
      UserIdPayload.new(id).to_json(res)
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
      UserPostPayload.new(id, expand, name).to_json(res)
    end
  else
    res.status_code = 404
    res.content_type = "text/plain"
    res << "Not Found"
  end
end

address = server.bind_tcp("127.0.0.1", port)
puts "[stdlib] listening on http://#{address}"
STDOUT.flush
server.listen
