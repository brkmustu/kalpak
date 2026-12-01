require "http"
require "json"
require "log"
require "uri"
require "./kemal/*"
require "./kemal/ext/*"
require "./kemal/helpers/*"

module Kemal
  Log = ::Log.for(self)

  {% if flag?(:linux) %}
    # :nodoc:
    lib LinuxPrctl
      PR_SET_PDEATHSIG = 1
      fun prctl(option : LibC::Int, arg2 : LibC::ULong, arg3 : LibC::ULong, arg4 : LibC::ULong, arg5 : LibC::ULong) : LibC::Int
    end
  {% end %}

  # How often the shutdown drain re-checks the in-flight request count.
  private DRAIN_POLL_INTERVAL    = 10.milliseconds
  private CLUSTER_WORKER_ENV     = "KEMAL_CLUSTER_WORKER"
  private CLUSTER_MASTER_PID_ENV = "KEMAL_CLUSTER_MASTER_PID"

  def self.cluster_worker? : Bool
    worker_id = ENV[CLUSTER_WORKER_ENV]?.try(&.to_i?)
    master_pid = ENV[CLUSTER_MASTER_PID_ENV]?.try(&.to_i64?)
    !worker_id.nil? && worker_id >= 1 && !master_pid.nil? && master_pid >= 1
  end

  # Overload of `self.run` with the default startup logging.
  def self.run(port : Int32?, args = ARGV, trap_signal : Bool = true)
    run(port, args, trap_signal) { }
  end

  # Overload of `self.run` without port.
  def self.run(args = ARGV, trap_signal : Bool = true)
    run(nil, args: args, trap_signal: trap_signal)
  end

  # Overload of `self.run` to allow just a block.
  def self.run(args = ARGV, &block)
    run(nil, args: args, trap_signal: true, &block)
  end

  # The command to run a `Kemal` application.
  #
  # If *port* is not given Kemal will use `Kemal::Config#port`
  #
  # To use custom command line arguments, set args to nil
  #
  # Returns once the server has been stopped - by `Kemal.stop` or by a termination
  # signal - and the requests that were being served at that moment have finished,
  # or `Kemal::Config#shutdown_timeout` has elapsed, whichever comes first.
  def self.run(port : Int32? = nil, args = ARGV, trap_signal : Bool = true, &)
    raw_args = args ? args.dup : ([] of String)
    Kemal::CLI.new args
    config = Kemal.config
    config.setup
    config.port = port if port

    setup_404

    server = config.server ||= HTTP::Server.new(config.handlers)

    config.running = true

    yield config

    # Abort if block called `Kemal.stop`
    return if !config.running

    if config.env != "test"
      if cluster_worker?
        {% unless flag?(:windows) %}
          return unless setup_cluster_worker_parent_guard(config)
        {% end %}
      end
      worker_count = config.resolved_workers
      if config.worker_mode == :processes && worker_count > 1 && !cluster_worker?
        {% if flag?(:windows) %}
          abort "Process cluster mode (worker_mode = :processes) is not supported on Windows; use worker_mode = :threads."
        {% else %}
          run_cluster_master(config, raw_args, worker_count, trap_signal)
          return
        {% end %}
      elsif config.worker_mode == :threads && worker_count > 1
        {% if compare_versions(Crystal::VERSION, "1.21.0") >= 0 %}
          Fiber::ExecutionContext.default.resize(worker_count)
        {% end %}
      end
    end

    # A test environment does not listen, so it has no signal to trap.
    setup_trap_signal if trap_signal && config.env != "test"

    if config.env != "test"
      if !server.each_address { |_| break true }
        reuse_port = config.reuse_port? || cluster_worker?
        {% if flag?(:without_openssl) %}
          {% if flag?(:windows) %}
            server.bind_tcp(config.host_binding, config.port)
          {% else %}
            server.bind_tcp(config.host_binding, config.port, reuse_port: reuse_port)
          {% end %}
        {% else %}
          if ssl = config.ssl
            {% if flag?(:windows) %}
              server.bind_tls(config.host_binding, config.port, ssl)
            {% else %}
              server.bind_tls(config.host_binding, config.port, ssl, reuse_port: reuse_port)
            {% end %}
          else
            {% if flag?(:windows) %}
              server.bind_tcp(config.host_binding, config.port)
            {% else %}
              server.bind_tcp(config.host_binding, config.port, reuse_port: reuse_port)
            {% end %}
          end
        {% end %}
      end
    end

    display_startup_message(config, server)

    server.listen if config.env != "test"

    # `HTTP::Server#listen` returns as soon as the listeners are closed, while the
    # requests they accepted are still being served on their own fibers. Falling off
    # the end of the program here would cut those off mid-response, so stay until
    # they are done - or give up on them after `shutdown_timeout`.
    wait_for_in_flight_requests(config)
  end

  def self.display_startup_message(config, server)
    if config.env != "test"
      addresses = server.addresses.join ", " { |address| "#{config.scheme}://#{address}" }
      Log.info { "[#{config.env}] #{config.app_name} is ready to lead at #{addresses}" }
    else
      Log.info { "[#{config.env}] #{config.app_name} is running in test mode. Server not listening" }
    end
  end

  # Stops accepting connections. Requests already being served are left to finish;
  # `Kemal.run` waits for them before it returns (see `Kemal::Config#shutdown_timeout`).
  def self.stop
    raise "#{Kemal.config.app_name} is already stopped. Cannot stop an already stopped server." if !config.running
    if server = config.server
      # Flag first: a health check that reads `Kemal.config.running` can start
      # reporting the drain before the listener is gone.
      config.running = false
      server.close unless server.closed?
    else
      raise "Cannot stop #{Kemal.config.app_name}: server instance is not set. Please ensure Kemal.run has been called before calling Kemal.stop."
    end
  end

  # Blocks until no request is in flight, or *config*.shutdown_timeout has passed.
  private def self.wait_for_in_flight_requests(config)
    remaining = config.shutdown_timeout

    until (in_flight = InitHandler::INSTANCE.in_flight).zero?
      if remaining <= Time::Span.zero
        Log.warn { "#{in_flight} request(s) still in flight after #{config.shutdown_timeout}; shutting down anyway" }
        return
      end

      sleep DRAIN_POLL_INTERVAL
      remaining -= DRAIN_POLL_INTERVAL
    end
  end

  {% unless flag?(:windows) %}
    private def self.setup_cluster_worker_parent_guard(config) : Bool
      expected_ppid = ENV[CLUSTER_MASTER_PID_ENV]?.try(&.to_i64?)
      return true unless expected_ppid

      {% if flag?(:linux) %}
        LinuxPrctl.prctl(
          LinuxPrctl::PR_SET_PDEATHSIG,
          LibC::ULong.new(Signal::TERM.value),
          LibC::ULong.new(0),
          LibC::ULong.new(0),
          LibC::ULong.new(0),
        )
      {% end %}

      if Process.ppid.to_i64 != expected_ppid
        Log.warn { "#{config.app_name} cluster worker exiting because master PID #{expected_ppid} is no longer running." }
        config.running = false
        return false
      end

      true
    end
  {% end %}

  private def self.run_cluster_master(config, raw_args : Array(String), worker_count : Int32, trap_signal : Bool) : Nil
    executable = Process.executable_path || abort "Cannot spawn cluster workers: Process.executable_path is unavailable."
    if config.port == 0
      Log.warn { "Cluster mode with port 0 assigns a distinct ephemeral port per worker; pass an explicit port for SO_REUSEPORT load balancing." }
    end

    children = Array(Process).new(worker_count)
    children_mutex = Mutex.new
    terminating = Atomic(UInt8).new(0_u8)
    master_pid = Process.pid.to_s

    if trap_signal
      Process.on_terminate do
        snapshot = children_mutex.synchronize { children.dup }
        if terminating.compare_and_set(0_u8, 1_u8)[1]
          Log.info { "#{config.app_name} cluster master stopping #{snapshot.size} worker(s)..." } if config.shutdown_message
          config.running = false
          snapshot.each do |child|
            child.signal(Signal::TERM) rescue nil
          end
        else
          snapshot.each do |child|
            child.signal(Signal::KILL) rescue nil
          end
          exit
        end
      end
    end

    Log.info { "[#{config.env}] #{config.app_name} cluster master spawning #{worker_count} SO_REUSEPORT workers on #{config.scheme}://#{config.host_binding}:#{config.port}" }

    worker_count.times do |i|
      break if terminating.get != 0_u8

      child = Process.new(
        executable,
        args: raw_args,
        env: {
          CLUSTER_WORKER_ENV     => (i + 1).to_s,
          CLUSTER_MASTER_PID_ENV => master_pid,
        },
        input: Process::Redirect::Inherit,
        output: Process::Redirect::Inherit,
        error: Process::Redirect::Inherit,
      )
      children_mutex.synchronize { children << child }
      if terminating.get != 0_u8
        child.signal(Signal::TERM) rescue nil
        break
      end
    end

    spawned = children_mutex.synchronize { children.dup }
    if spawned.empty?
      config.running = false
      return
    end

    exits = Channel({Int32, Process::Status}).new(spawned.size)
    spawned.each_with_index do |child, idx|
      spawn do
        exits.send({idx + 1, child.wait})
      end
    end

    unexpected_failure = false
    spawned.size.times do
      worker_id, status = exits.receive
      if !status.success? && terminating.get == 0_u8
        unexpected_failure = true
        Log.error { "#{config.app_name} cluster worker ##{worker_id} exited unexpectedly (status=#{status.exit_code}); stopping cluster." }
        if terminating.compare_and_set(0_u8, 1_u8)[1]
          config.running = false
          spawned.each do |child|
            child.signal(Signal::TERM) rescue nil
          end
        end
      end
    end

    config.running = false
    exit 1 if unexpected_failure
  end

  private def self.setup_404
    unless Kemal.config.error_handlers.has_key?(404)
      error 404 do
        render_404
      end
    end
  end

  private def self.setup_trap_signal
    Process.on_terminate do
      if Kemal.config.running
        Log.info { "#{Kemal.config.app_name} is going to take a rest!" } if Kemal.config.shutdown_message
        # Only closes the listeners; `Kemal.run` is what waits for the requests still
        # being served, then returns. Nothing to `exit` here.
        Kemal.stop
      else
        # A second signal during the drain means "now": stop waiting for whatever is
        # still in flight.
        exit
      end
    end
  end
end
