# frozen_string_literal: true

module Xeno
  class Engine < ::Rails::Engine
    isolate_namespace Xeno

    # agent/ is a Zeitwerk root namespaced under Xeno with per-slot submodules:
    # agent/tools/get_weather.rb defines Xeno::Tools::GetWeather. Non-constant files are xeno's to
    # load: agent.rb is a config DSL, schedules/ holds markdown, channels/ and connections/ are DSL
    # slots, lib/ is plain shared Ruby required by the author.
    initializer "xeno.agent_autoload", before: :setup_main_autoloader do |app|
      agent_root = Xeno.agent_root
      if agent_root&.directory?
        autoloader = Rails.autoloaders.main
        autoloader.push_dir(agent_root, namespace: Xeno)
        autoloader.ignore(agent_root.join("agent.rb"))
        autoloader.ignore(agent_root.join("instructions.rb"))
        %w[schedules channels connections hooks skills memory lib].each do |dir|
          autoloader.ignore(agent_root.join(dir))
        end
        # Rails watches only .rb files under an autoload dir, so name instructions.md itself.
        app.config.watchable_files << agent_root.join("instructions.md").to_s
        app.config.watchable_dirs[agent_root.join("skills").to_s] = %w[md]
        app.config.watchable_dirs[agent_root.join("memory").to_s] = %w[rb]
      end
    end

    # The cached definition holds tool classes; drop it whenever the app reloads so dev picks up
    # edits under agent/.
    config.to_prepare do
      Xeno.reset_definition!
    end
  end
end
