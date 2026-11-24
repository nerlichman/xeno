# frozen_string_literal: true

require "test_helper"
require "xeno/standalone/queue_config"

class StandaloneQueueConfigTest < ActiveSupport::TestCase
  KEYS = %w[SOLID_QUEUE_CONFIG XENO_TURN_CONCURRENCY RAILS_MAX_THREADS].freeze

  setup do
    @root = Pathname(Dir.mktmpdir)
    FileUtils.mkdir_p(@root.join("storage"))
    @saved = ENV.to_hash.slice(*KEYS)
    KEYS.each { |key| ENV.delete(key) }
  end

  teardown do
    FileUtils.rm_rf(@root)
    KEYS.each { |key| @saved.key?(key) ? ENV[key] = @saved[key] : ENV.delete(key) }
  end

  test "writes a worker config with the default concurrency and points Solid Queue at it" do
    Xeno::Standalone.write_queue_config!(@root)

    config = YAML.safe_load_file(@root.join("storage", "queue.yml")).fetch(Rails.env.to_s)
    assert_equal 10, config["workers"].first["threads"]
    assert_equal "*", config["workers"].first["queues"]
    assert config["dispatchers"].any?, "delayed jobs need a dispatcher"
    assert_equal @root.join("storage", "queue.yml").to_s, ENV["SOLID_QUEUE_CONFIG"],
                 "absolute, so a process started elsewhere finds it"
  end

  test "a concurrency that would run no turns, or is not a number, is corrected with a warning" do
    { "0" => [ 1, true ], "-4" => [ 1, true ], "abc" => [ 10, true ], "ten" => [ 10, true ],
      " 12 " => [ 12, false ] }.each do |raw, (threads, warns)|
      ENV["XENO_TURN_CONCURRENCY"] = raw
      ENV.delete("SOLID_QUEUE_CONFIG")
      Xeno::Standalone.instance_variable_set(:@warned, nil)
      _out, err = capture_io { Xeno::Standalone.write_queue_config!(@root) }

      config = YAML.safe_load_file(@root.join("storage", "queue.yml")).fetch(Rails.env.to_s)
      assert_equal threads, config["workers"].first["threads"], "XENO_TURN_CONCURRENCY=#{raw.inspect}"
      assert_equal warns, err.include?("xeno: XENO_TURN_CONCURRENCY=#{raw.inspect}"), "warning for #{raw.inspect}"
    end
  end

  test "XENO_TURN_CONCURRENCY sets the worker threads" do
    ENV["XENO_TURN_CONCURRENCY"] = "24"
    Xeno::Standalone.write_queue_config!(@root)

    config = YAML.safe_load_file(@root.join("storage", "queue.yml")).fetch(Rails.env.to_s)
    assert_equal 24, config["workers"].first["threads"]
  end

  test "an app-owned config/queue.yml wins" do
    FileUtils.mkdir_p(@root.join("config"))
    File.write(@root.join("config", "queue.yml"), "test:\n  workers:\n    - threads: 1\n")

    Xeno::Standalone.write_queue_config!(@root)

    assert_not File.exist?(@root.join("storage", "queue.yml"))
    assert_nil ENV["SOLID_QUEUE_CONFIG"]
  end

  test "an explicit SOLID_QUEUE_CONFIG wins" do
    ENV["SOLID_QUEUE_CONFIG"] = "config/custom_queue.yml"

    Xeno::Standalone.write_queue_config!(@root)

    assert_not File.exist?(@root.join("storage", "queue.yml"))
    assert_equal "config/custom_queue.yml", ENV["SOLID_QUEUE_CONFIG"]
  end

  test "the database pool covers concurrent turns, their beaters, and the web threads" do
    ENV["XENO_TURN_CONCURRENCY"] = "10"
    ENV["RAILS_MAX_THREADS"] = "5"
    assert_equal 30, Xeno::Standalone.database_pool_size

    ENV["XENO_TURN_CONCURRENCY"] = "1"
    ENV["RAILS_MAX_THREADS"] = "1"
    assert_equal 10, Xeno::Standalone.database_pool_size, "never below the old default of 10"
  end
end
