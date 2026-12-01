require "./spec_helper"

describe "Config" do
  it "sets default port to 3000" do
    Kemal::Config.new.port.should eq 3000
  end

  it "sets default environment to development" do
    Kemal::Config.new.env.should eq "development"
  end

  it "sets environment to production" do
    config = Kemal.config
    config.env = "production"
    config.env.should eq "production"
  end

  it "shows exceptions only in development unless told otherwise" do
    config = Kemal.config
    config.env = "development"
    config.show_exceptions?.should be_true

    config.env = "staging"
    config.show_exceptions?.should be_false

    config.show_exceptions = true
    config.show_exceptions?.should be_true

    config.env = "development"
    config.show_exceptions = false
    config.show_exceptions?.should be_false
  end

  it "sets default powered_by_header to false" do
    Kemal::Config.new.powered_by_header?.should be_false
  end

  it "sets host binding" do
    config = Kemal.config
    config.host_binding = "127.0.0.1"
    config.host_binding.should eq "127.0.0.1"
  end

  it "adds a custom handler" do
    config = Kemal.config
    config.add_handler CustomTestHandler.new
    Kemal.config.setup
    config.handlers.size.should eq(7)
  end

  it "toggles the shutdown message" do
    config = Kemal.config
    config.shutdown_message = false
    config.shutdown_message.should be_false
    config.shutdown_message = true
    config.shutdown_message.should be_true
  end

  it "waits up to 30 seconds for in-flight requests on shutdown by default" do
    Kemal::Config.new.shutdown_timeout.should eq 30.seconds
  end

  it "adds custom options" do
    config = Kemal.config
    ARGV.push("--test")
    ARGV.push("FOOBAR")
    test_option = nil

    config.extra_options do |parser|
      parser.on("--test TEST_OPTION", "Test an option") do |opt|
        test_option = opt
      end
    end
    Kemal::CLI.new ARGV
    test_option.should eq("FOOBAR")
  end

  it "gets the version from shards.yml" do
    Kemal::VERSION.should_not be("")
  end

  it "sets application name" do
    config = Kemal.config
    config.app_name.should eq "Kemal"
    config.app_name = "testapp"
    config.app_name.should eq "testapp"
  end

  it "configures multi-core workers, worker_mode, and reuse_port with safe defaults" do
    config = Kemal::Config.new
    config.workers.should eq 1
    config.worker_mode.should eq :threads
    config.reuse_port?.should be_false

    config.workers = :auto
    config.workers.should be >= 1
    config.resolved_workers.should eq config.workers

    config.worker_mode = :processes
    config.worker_mode.should eq :processes
    config.reuse_port = true
    config.reuse_port?.should be_true

    expect_raises(ArgumentError) { config.workers = :invalid }
    expect_raises(ArgumentError) { config.workers = 0 }
    expect_raises(ArgumentError) { config.workers = -1 }
    expect_raises(ArgumentError) { config.workers = Kemal::Config::MAX_WORKERS + 1 }
    expect_raises(ArgumentError) { config.worker_mode = :invalid }

    config.clear
    config.workers.should eq 1
    config.worker_mode.should eq :threads
    config.reuse_port?.should be_false
  end
end
