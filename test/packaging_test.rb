# frozen_string_literal: true

require "test_helper"
require "open3"

# What an app gets when it installs xeno: the dependency versions the gem admits, the Gemfile a
# new standalone app starts from, and what that app says when it boots.
class PackagingTest < ActiveSupport::TestCase
  ROOT = File.expand_path("..", __dir__)

  def assert_admits(name, admitted:, refused:)
    spec = Gem::Specification.load(File.join(ROOT, "xeno.gemspec"))
    requirement = spec.dependencies.find { |dependency| dependency.name == name }.requirement
    admitted.each { |version| assert requirement.satisfied_by?(Gem::Version.new(version)), "#{name} #{version}" }
    refused.each { |version| refute requirement.satisfied_by?(Gem::Version.new(version)), "#{name} #{version}" }
  end

  test "the gemspec admits only the minor releases the suite has run on" do
    assert_admits "ruby_llm", admitted: %w[2.2.3 2.2.9], refused: %w[2.2.2 2.3.0 3.0.0]
    assert_admits "mcp", admitted: %w[1.10.0 1.11.0 1.12.0 1.13.0 1.13.4], refused: %w[1.9.0 1.14.0 2.0.0]
  end

  test "xeno new pins the app to the minor release that made it" do
    Dir.mktmpdir do |dir|
      app = File.join(dir, "demo_agent")
      assert system(RbConfig.ruby, File.join(ROOT, "exe/xeno"), "new", app, out: File::NULL)

      major, minor = Xeno::VERSION.split(".")
      assert_includes File.readlines(File.join(app, "Gemfile"), chomp: true), %(gem "xeno", "~> #{major}.#{minor}.0")
    end
  end

  test "a standalone app boots without asking for gems it does not need" do
    Dir.mktmpdir do |dir|
      # Its own SQLite file under dir, whatever database this suite runs on.
      env = { "BUNDLE_GEMFILE" => File.join(ROOT, "Gemfile"), "XENO_SKIP_MODEL_REFRESH" => "1",
              "RAILS_ENV" => "development", "DATABASE_URL" => nil, "XENO_DATABASE" => nil }
      output, status = Open3.capture2e(
        env, RbConfig.ruby, "-rbundler/setup", "-I", File.join(ROOT, "lib"), "-e", 'require "xeno/standalone"; Xeno.rails_app',
        chdir: dir
      )

      assert status.success?, output
      refute_match(/image_processing/, output)
    end
  end

  test "a standalone app keeps its routes when it reloads after an edit under agent/" do
    Dir.mktmpdir do |dir|
      env = { "BUNDLE_GEMFILE" => File.join(ROOT, "Gemfile"), "XENO_SKIP_MODEL_REFRESH" => "1",
              "RAILS_ENV" => "development", "DATABASE_URL" => nil, "XENO_DATABASE" => nil }
      script = <<~RUBY
        require "xeno/standalone"
        Xeno.rails_app
        Rails.application.reloader.reload!
        puts "routes: " + Rails.application.routes.routes.map { |route| route.path.spec.to_s }.join(" ")
      RUBY
      output, status = Open3.capture2e(env, RbConfig.ruby, "-rbundler/setup", "-I", File.join(ROOT, "lib"), "-e", script,
                                       chdir: dir)

      assert status.success?, output
      assert_includes output[/^routes: .*$/].to_s.split, "/agent"
    end
  end

  test "a standalone app in development reloads after an edit to instructions.md alone" do
    Dir.mktmpdir do |dir|
      FileUtils.mkdir_p(File.join(dir, "agent"))
      instructions = File.join(dir, "agent", "instructions.md")
      File.write(instructions, "Before.")
      File.utime(Time.now - 60, Time.now - 60, instructions)
      env = { "BUNDLE_GEMFILE" => File.join(ROOT, "Gemfile"), "XENO_SKIP_MODEL_REFRESH" => "1",
              "RAILS_ENV" => "development", "DATABASE_URL" => nil, "XENO_DATABASE" => nil }
      script = <<~RUBY
        require "xeno/standalone"
        Xeno.rails_app
        File.write(#{instructions.inspect}, "After.")
        puts "reloads: " + Rails.application.reloader.check!.to_s
      RUBY
      output, status = Open3.capture2e(env, RbConfig.ruby, "-rbundler/setup", "-I", File.join(ROOT, "lib"), "-e", script,
                                       chdir: dir)

      assert status.success?, output
      assert_includes output, "reloads: true"
    end
  end

  # Boots a standalone app in +dir+ in production, where it eager-loads, on its own SQLite file
  # whatever database this suite runs on.
  def boot_in_production(dir)
    env = { "BUNDLE_GEMFILE" => File.join(ROOT, "Gemfile"), "XENO_SKIP_MODEL_REFRESH" => "1",
            "RAILS_ENV" => "production", "DATABASE_URL" => nil, "XENO_DATABASE" => nil }
    Open3.capture2e(env, RbConfig.ruby, "-rbundler/setup", "-I", File.join(ROOT, "lib"), "-e",
                    'require "xeno/standalone"; Xeno.rails_app; puts "booted"', chdir: dir)
  end

  test "a standalone app boots in production" do
    Dir.mktmpdir do |dir|
      FileUtils.mkdir_p(File.join(dir, "agent"))
      File.write(File.join(dir, "agent", "instructions.md"), "You are a test agent.\n")
      output, status = boot_in_production(dir)

      assert status.success?, output.lines.grep(/Error/).first(3).join
      assert_includes output.lines(chomp: true), "booted"
    end
  end

  test "an app with a connection boots in production" do
    Dir.mktmpdir do |dir|
      FileUtils.mkdir_p(File.join(dir, "agent", "connections"))
      File.write(File.join(dir, "agent", "instructions.md"), "You are a test agent.\n")
      FileUtils.cp(File.join(ROOT, "lib/generators/xeno/install/templates/connection.rb.example"),
                   File.join(dir, "agent", "connections", "linear.rb"))
      output, status = boot_in_production(dir)

      assert status.success?, output.lines.grep(/Error/).first(3).join
      assert_includes output.lines(chomp: true), "booted"
    end
  end

  test "xeno info reads the app's .env, as xeno server does" do
    Dir.mktmpdir do |dir|
      app = File.join(dir, "demo_agent")
      assert system(RbConfig.ruby, File.join(ROOT, "exe/xeno"), "new", app, out: File::NULL)
      File.write(File.join(app, ".env"), "ANTHROPIC_API_KEY=key-from-dotenv\n")
      File.write(File.join(app, "agent", "agent.rb"), <<~AGENT)
        RubyLLM.configure { |c| c.anthropic_api_key = ENV["ANTHROPIC_API_KEY"] }

        Xeno.agent do
          model "claude-sonnet-4-6"
        end
      AGENT

      env = { "BUNDLE_GEMFILE" => File.join(ROOT, "Gemfile"), "XENO_SKIP_MODEL_REFRESH" => "1",
              "RAILS_ENV" => "development", "DATABASE_URL" => nil, "XENO_DATABASE" => nil,
              "ANTHROPIC_API_KEY" => nil }
      output, status = Open3.capture2e(
        env, RbConfig.ruby, "-rbundler/setup", "-I", File.join(ROOT, "lib"), File.join(ROOT, "exe/xeno"), "info",
        chdir: app
      )

      assert status.success?, output
      assert_match(/^Model: claude-sonnet-4-6$/, output)
      assert_empty output.lines.grep(/anthropic_api_key/)
    end
  end
end
