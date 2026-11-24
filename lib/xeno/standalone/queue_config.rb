# frozen_string_literal: true

require "yaml"

module Xeno
  module Standalone
    module_function

    DEFAULT_TURN_CONCURRENCY = 10

    # How many turns the standalone process runs at once. Tune with XENO_TURN_CONCURRENCY;
    # the default is 10. Without this config Solid Queue would fall back to 3 worker threads
    # without saying so anywhere. A value that is not a whole number falls back to the default
    # and one below 1 becomes 1, each with a warning: zero worker threads would run nothing.
    def turn_concurrency
      raw = ENV["XENO_TURN_CONCURRENCY"]
      return DEFAULT_TURN_CONCURRENCY if raw.nil?

      value = Integer(raw.strip, 10, exception: false)
      if value.nil?
        warn_once("XENO_TURN_CONCURRENCY=#{raw.inspect} is not a whole number; using #{DEFAULT_TURN_CONCURRENCY}")
        DEFAULT_TURN_CONCURRENCY
      elsif value < 1
        warn_once("XENO_TURN_CONCURRENCY=#{raw.inspect} would run no turns; using 1")
        1
      else
        value
      end
    end

    # Boot reads the setting twice (pool size, worker config); say it once.
    def warn_once(message)
      @warned ||= Set.new
      Kernel.warn("xeno: #{message}") if @warned.add?(message)
    end

    # The connection pool the one standalone process needs: two per concurrent turn (the job
    # thread and its heartbeat beater), one per Puma web thread, and a handful for Solid
    # Queue's own polling, heartbeat and dispatcher threads.
    def database_pool_size
      web_threads = ENV.fetch("RAILS_MAX_THREADS", 5).to_i
      [ turn_concurrency * 2 + web_threads + 5, 10 ].max
    end

    # Writes the gem-owned Solid Queue config under storage/ (same pattern as recurring.yml)
    # so the worker ceiling is visible and tunable. An app-owned config/queue.yml or an
    # explicit SOLID_QUEUE_CONFIG always wins. Fiber workers stay an app-side opt-in via an
    # own queue.yml — see docs/configuration.md.
    def write_queue_config!(root, env: Rails.env)
      return if ENV["SOLID_QUEUE_CONFIG"]
      return if root.join("config", "queue.yml").exist?

      section = {
        "workers" => [ { "queues" => "*", "threads" => turn_concurrency, "polling_interval" => 0.1 } ],
        "dispatchers" => [ { "polling_interval" => 1 } ]
      }
      path = root.join("storage", "queue.yml")
      File.write(path, YAML.dump({ env.to_s => section }))
      ENV["SOLID_QUEUE_CONFIG"] = path.to_s
    end
  end
end
