require "json"
require "../src/kemal"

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

{% if compare_versions(Crystal::VERSION, "1.21.0") >= 0 %}
  if workers = ENV["BENCH_WORKERS"]?.try(&.to_i?)
    Fiber::ExecutionContext.default.resize(workers) if workers > 0
  end
{% end %}

port = ENV["PORT"]?.try(&.to_i?) || 3000

Kemal.config.env = "production"
Kemal.config.logging = ENV["BENCH_LOGGING"]? == "true"
Kemal.config.serve_static = ENV["BENCH_STATIC"]? == "true"
Kemal.config.shutdown_message = false

get "/" do |env|
  env.text("Hello, World!", content_type: "text/plain")
end

get "/json" do |env|
  env.json(MessagePayload.new("Hello, World!"))
end

get "/users/:id" do |env|
  env.json(UserIdPayload.new(env.params.url["id"]))
end

post "/users/:id" do |env|
  id = env.params.url["id"]
  expand = env.params.query["expand"]? || ""
  name = env.params.json["name"]?.try(&.to_s) || ""
  env.json(UserPostPayload.new(id, expand, name))
end

Kemal.run(port: port, args: nil)
