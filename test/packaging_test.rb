# frozen_string_literal: true

require "test_helper"

# What an app gets when it installs xeno: the dependency versions the gem admits, and the
# Gemfile a new standalone app starts from.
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
    assert_admits "mcp", admitted: %w[1.10.0 1.11.0 1.11.4], refused: %w[1.9.0 1.12.0 2.0.0]
  end

  test "xeno new pins the app to the minor release that made it" do
    Dir.mktmpdir do |dir|
      app = File.join(dir, "demo_agent")
      assert system(RbConfig.ruby, File.join(ROOT, "exe/xeno"), "new", app, out: File::NULL)

      major, minor = Xeno::VERSION.split(".")
      assert_includes File.readlines(File.join(app, "Gemfile"), chomp: true), %(gem "xeno", "~> #{major}.#{minor}.0")
    end
  end
end
