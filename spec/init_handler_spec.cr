require "./spec_helper"

describe "Kemal::InitHandler" do
  it "initializes context with Content-Type: text/html" do
    request = HTTP::Request.new("GET", "/")
    io = IO::Memory.new
    response = HTTP::Server::Response.new(io)
    context = HTTP::Server::Context.new(request, response)
    Kemal::InitHandler::INSTANCE.next = ->(_context : HTTP::Server::Context) { }
    Kemal::InitHandler::INSTANCE.call(context)
    context.response.headers["Content-Type"].should eq "text/html"
  end

  it "initializes context with Date header" do
    request = HTTP::Request.new("GET", "/")
    io = IO::Memory.new
    response = HTTP::Server::Response.new(io)
    context = HTTP::Server::Context.new(request, response)
    Kemal::InitHandler::INSTANCE.next = ->(_context : HTTP::Server::Context) { }
    Kemal::InitHandler::INSTANCE.call(context)
    date = context.response.headers["Date"]?.should_not be_nil
    date = HTTP.parse_time(date).should_not be_nil
    date.should be_close(Time.utc, 1.second)
  end

  it "does not initialize context with X-Powered-By by default" do
    request = HTTP::Request.new("GET", "/")
    io = IO::Memory.new
    response = HTTP::Server::Response.new(io)
    context = HTTP::Server::Context.new(request, response)
    Kemal::InitHandler::INSTANCE.call(context)
    context.response.headers["X-Powered-By"]?.should be_nil
  end

  it "initializes context with X-Powered-By: Kemal when enabled" do
    Kemal.config.powered_by_header = true
    request = HTTP::Request.new("GET", "/")
    io = IO::Memory.new
    response = HTTP::Server::Response.new(io)
    context = HTTP::Server::Context.new(request, response)
    Kemal::InitHandler::INSTANCE.call(context)
    context.response.headers["X-Powered-By"].should eq "Kemal"
  ensure
    Kemal.config.powered_by_header = false
  end

  it "tracks sharded in_flight count accurately across concurrent requests" do
    handler = Kemal::InitHandler.new
    seen_in_flight = 0
    handler.next = ->(_context : HTTP::Server::Context) {
      seen_in_flight = handler.in_flight
    }

    handler.in_flight.should eq 0

    done = Channel(Nil).new
    8.times do
      spawn do
        request = HTTP::Request.new("GET", "/")
        response = HTTP::Server::Response.new(IO::Memory.new)
        context = HTTP::Server::Context.new(request, response)
        handler.call(context)
        done.send(nil)
      end
    end
    8.times { done.receive }

    seen_in_flight.should be >= 1
    handler.in_flight.should eq 0
  end

  it "returns a valid cached Date header across repeated calls" do
    handler = Kemal::InitHandler.new
    handler.next = ->(_context : HTTP::Server::Context) { }

    first_ctx = HTTP::Server::Context.new(HTTP::Request.new("GET", "/"), HTTP::Server::Response.new(IO::Memory.new))
    second_ctx = HTTP::Server::Context.new(HTTP::Request.new("GET", "/"), HTTP::Server::Response.new(IO::Memory.new))

    handler.call(first_ctx)
    handler.call(second_ctx)

    first_date = HTTP.parse_time(first_ctx.response.headers["Date"]).should_not be_nil
    second_date = HTTP.parse_time(second_ctx.response.headers["Date"]).should_not be_nil
    first_date.should be_close(Time.utc, 2.seconds)
    second_date.should be_close(Time.utc, 2.seconds)
  end
end
