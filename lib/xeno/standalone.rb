# frozen_string_literal: true

# = Standalone mode
#
# An agent shouldn't need a whole Rails app of its own. `xeno new my-agent` scaffolds a directory
# with a handful of visible files — agent/, a Gemfile, config.ru, .gitignore — and the entire
# Rails::Application lives here, inside the gem:
#
#   # config.ru
#   require "xeno/standalone"
#   run Xeno.rails_app
#
# `xeno server` boots it as one process with zero external services: SQLite for storage, Solid
# Queue inside Puma for jobs, migrations applied at boot. When the agent outgrows this, mount the
# engine in a full Rails app and bring the agent/ directory along unchanged.
require "rails"
require "active_model/railtie"
require "active_record/railtie"
require "active_job/railtie"
require "action_controller/railtie"
require "action_view/railtie"
require "active_storage/engine"

# A config.ru-only app has no Bundler.require(*Rails.groups); pull in what the scaffolded Gemfile
# provides.
require "solid_queue"
require "sqlite3"

require "xeno"
require "xeno/schedules"
require "xeno/standalone/local_secret"
require "xeno/standalone/model_refresh"
require "xeno/standalone/queue_config"
require "yaml"

module Xeno
  class StandaloneApplication < Rails::Application
    APP_ROOT = Pathname(Dir.pwd)

    config.root = APP_ROOT
    config.load_defaults Rails::VERSION::STRING.to_f
    config.eager_load = ENV["RAILS_ENV"] == "production"
    config.consider_all_requests_local = ENV["RAILS_ENV"] != "production"
    config.api_only = false
    config.logger = ActiveSupport::TaggedLogging.logger($stdout)
    config.log_level = ENV.fetch("LOG_LEVEL", "info")

    config.active_record.dump_schema_after_migration = false
    config.active_job.queue_adapter = :solid_queue

    # One durable file under storage/ for everything: app rows + queue.
    config.paths["db/migrate"] = [ Xeno::Engine.root.join("db", "migrate").to_s ]

    # Inbound attachments land on disk under storage/files (the blobs' rows live in the same
    # SQLite file as everything else).
    config.active_storage.service = :xeno_local
    config.active_storage.service_configurations = {
      "xeno_local" => { "service" => "Disk", "root" => APP_ROOT.join("storage", "files").to_s }
    }
    # Files reach the model as they came: nothing makes image variants, so the app does not need
    # the image_processing gem Active Storage asks for at every boot.
    config.active_storage.variant_processor = :disabled

    def config.database_configuration
      {
        Rails.env => {
          "primary" => {
            "adapter" => "sqlite3",
            "database" => ENV.fetch("XENO_DATABASE", "storage/xeno_#{Rails.env}.sqlite3"),
            # Sized for the whole one-process stack: concurrent turns (worker threads plus their
            # heartbeat beaters), web threads, and Solid Queue's own machinery.
            "pool" => Xeno::Standalone.database_pool_size,
            # Web and Solid Queue's forked processes share this one file; without a busy timeout the
            # sqlite3 adapter does not wait for locks and every collision raises
            # SQLite3::BusyException. Same 5s default rails new generates.
            "timeout" => ENV.fetch("XENO_DATABASE_TIMEOUT", 5000).to_i
          }
        }
      }
    end

    config.secret_key_base = ENV["SECRET_KEY_BASE"] || Xeno::Standalone.local_secret(APP_ROOT)
  end

  module Standalone # :nodoc:
    module_function

    # Boot: initialize the app, then bring the database up to date — the engine's migrations plus
    # Solid Queue's tables (loaded straight from the solid_queue gem's install template).
    def boot!
      ENV["RAILS_ENV"] ||= "development"
      FileUtils.mkdir_p(StandaloneApplication::APP_ROOT.join("storage"))

      app = Rails.application || StandaloneApplication.instance
      unless app.initialized?
        # Prepended, not drawn: a development reload (an edit under agent/) redraws the routes from
        # route files, which this app has none of, and keeps only prepended and appended blocks.
        app.routes.prepend do
          mount Xeno::Engine => "/agent"
          root to: redirect("/agent/dev")
        end
        app.initialize!
      end

      migrate!
      refresh_models!
      write_recurring_config!
      write_queue_config!(StandaloneApplication::APP_ROOT)
      Rails.application
    end

    # Solid Queue's recurring machinery fires the reaper (always) and the compiled schedules
    # (outside development) in standalone mode. The file lives under storage/ so the scaffold stays
    # four visible files; the env var points Solid Queue's supervisor at it.
    def write_recurring_config!
      section = { Xeno::Schedules::REAPER_KEY => Xeno::Schedules.reaper_entry }
      unless Rails.env.development?
        Xeno.definition.schedules.each do |name, schedule|
          section["#{Xeno::Schedules::MANAGED_PREFIX}#{name}"] = {
            "class" => "Xeno::ScheduleJob", "args" => [ name ], "schedule" => schedule.cron
          }
        end
      end

      path = StandaloneApplication::APP_ROOT.join("storage", "recurring.yml")
      File.write(path, YAML.dump({ Rails.env.to_s => section }))
      ENV["SOLID_QUEUE_RECURRING_SCHEDULE"] ||= path.to_s
    end

    def migrate!
      migration_paths = [
        Xeno::Engine.root.join("db", "migrate").to_s,
        # ActiveStorage's own tables, straight from the gem (what active_storage:install copies).
        File.join(Gem::Specification.find_by_name("activestorage").gem_dir, "db", "migrate")
      ]
      ActiveRecord::MigrationContext.new(migration_paths).migrate

      connection = ActiveRecord::Base.lease_connection
      unless connection.table_exists?("solid_queue_jobs")
        load queue_schema_path
      end
    end

    def queue_schema_path
      spec = Gem::Specification.find_by_name("solid_queue")
      File.join(spec.gem_dir, "lib", "generators", "solid_queue", "install", "templates", "db", "queue_schema.rb")
    end

    # The gem-owned puma config used by `xeno server` — Solid Queue runs inside Puma
    # (SOLID_QUEUE_IN_PUMA), one process total.
    def puma_config_path
      File.expand_path("standalone/puma.rb", __dir__)
    end
  end

  def self.rails_app
    Standalone.boot!
  end
end
