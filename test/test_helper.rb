# frozen_string_literal: true

# Configure Rails Environment
ENV["RAILS_ENV"] = "test"

require_relative "../test/dummy/config/environment"
ActiveRecord::Migrator.migrations_paths = [ File.expand_path("../test/dummy/db/migrate", __dir__) ]
ActiveRecord::Migrator.migrations_paths << File.expand_path("../db/migrate", __dir__)
# Bring the dummy app's test database up to date with the engine's migrations
# (before rails/test_help, whose pending-migration check would abort).
ActiveRecord::MigrationContext.new(ActiveRecord::Migrator.migrations_paths).migrate

require "rails/test_help"

Dir[File.expand_path("support/**/*.rb", __dir__)].sort.each { |f| require f }

# Load fixtures from the engine
if ActiveSupport::TestCase.respond_to?(:fixture_paths=)
  ActiveSupport::TestCase.fixture_paths = [ File.expand_path("fixtures", __dir__) ]
  ActionDispatch::IntegrationTest.fixture_paths = ActiveSupport::TestCase.fixture_paths
  ActiveSupport::TestCase.file_fixture_path = File.expand_path("fixtures", __dir__) + "/files"
  ActiveSupport::TestCase.fixtures :all
end

# The suite runs on the gem's public test helpers (xeno/test_helper) — dogfood.
require "xeno/test_helper"

module SuiteHelpers
  # A chat wired to the fake server.
  def fake_chat(model: "fake-model", **options)
    RubyLLM.chat(model: model, provider: :ollama, assume_model_exists: true, **options)
  end

  # The outcomes of a session's +type+ events (turn.settled, call.settled, ...), in stream order.
  def outcomes(session, type)
    session.events.where(event_type: type).order(:index).map { |event| event.data["outcome"] }
  end
end

class ActiveSupport::TestCase
  include Xeno::TestHelper
  include SuiteHelpers
end
