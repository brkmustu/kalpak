require "http"

module Kemal
  # Initializes the context with default values, such as
  # *Content-Type* or *X-Powered-By* headers.
  class InitHandler
    include HTTP::Handler

    INSTANCE = new

    private IN_FLIGHT_SHARDS = 64

    # Heap-allocated 64-byte cache-line padded atomic counter so parallel workers
    # do not contend on a single shared cache line on every request.
    private class PaddedCounter
      @count = Atomic(Int32).new(0)
      @pad = StaticArray(UInt8, 60).new(0_u8)

      def add(delta : Int32) : Int32
        @count.add(delta)
      end

      def sub(delta : Int32) : Int32
        @count.sub(delta)
      end

      def get : Int32
        @count.get
      end
    end

    @cached_date = Atomic(String).new("")
    @date_ticker_started = Atomic(UInt8).new(0_u8)

    # Requests that have entered the chain and not yet left it. `Kemal.run` waits for
    # this to reach zero after the listeners close, so that a shutdown does not cut off
    # the responses that were being written when the signal arrived. Sharded across
    # padded slots to eliminate cache-line bouncing under parallel execution contexts.
    @in_flight_shards = StaticArray(PaddedCounter, IN_FLIGHT_SHARDS).new { PaddedCounter.new }

    # The number of requests currently being served. A WebSocket or SSE connection
    # counts for as long as it stays open.
    def in_flight : Int32
      @in_flight_shards.sum(&.get)
    end

    def call(context : HTTP::Server::Context)
      shard = ((Fiber.current.object_id >> 4) & (IN_FLIGHT_SHARDS - 1)).to_i32
      @in_flight_shards.unsafe_fetch(shard).add(1)
      context.response.headers.add "X-Powered-By", "Kemal" if Kemal.config.powered_by_header?
      context.response.content_type = "text/html" unless context.response.headers.has_key?("Content-Type")
      context.response.headers.add "Date", date_header
      call_next context
    ensure
      @in_flight_shards.unsafe_fetch(shard).sub(1) if shard
      # Uploads are spooled to disk by `Kemal::ParamParser` the moment anything
      # touches `params` - including `params.body` on a multipart request, which
      # writes every file part out just to read one form field. That can happen
      # in a `before` filter or in custom middleware, so cleanup cannot belong to
      # `Kemal::RouteHandler`: a `halt` that matches a custom `error` handler, an
      # exception raised in a filter, and middleware that answers without calling
      # the next handler all skip the route handler entirely, leaving the
      # temporary files behind for good. This handler heads Kemal's chain, so it
      # unwinds whatever the rest of it did (#776).
      #
      # A handler registered at position 0 - `use handler, 0` - sits ahead of
      # this one and can answer without ever reaching it. That position already
      # means "before Kemal touches the response", response defaults included, so
      # such a handler owns the cleanup for anything it parses itself.
      begin
        context.params?.try &.cleanup_temporary_files
      rescue ex
        # `Kemal::ExceptionHandler` is further down the chain, so an exception
        # raised here would escape Kemal entirely and drop the client's
        # connection mid-response. A temp file that resists removal is worth a
        # log line, not a broken response.
        Log.error(exception: ex) { "Failed to clean up uploaded temporary files" }
      end
    end

    private def date_header : String
      cached = @cached_date.get
      return cached unless cached.empty?

      start_date_ticker!
      @cached_date.get
    end

    private def start_date_ticker! : Nil
      if @date_ticker_started.compare_and_set(0_u8, 1_u8)[1]
        @cached_date.set(HTTP.format_time(Time.utc))
        spawn(name: "kemal-date-ticker") do
          loop do
            sleep 500.milliseconds
            @cached_date.set(HTTP.format_time(Time.utc))
          end
        end
      else
        while @cached_date.get.empty?
          Fiber.yield
        end
      end
    end
  end
end
