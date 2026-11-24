# frozen_string_literal: true

source "https://rubygems.org"

# Specify your gem's dependencies in xeno.gemspec.
gemspec

gem "puma"

gem "sqlite3"

# The suite on Postgres: DATABASE_URL=postgres:///xeno_test bin/rails test (see CONTRIBUTING.md).
# Some behaviour, such as savepoints and row locks, only shows there.
gem "pg"

gem "propshaft"

# Dummy-app ActiveJob backend where a real queue is needed.
gem "solid_queue"

# Fake Chat-Completions server used by the deterministic test harness.
gem "webrick"

# The .env loader standalone apps start with, for the CLI tests.
gem "dotenv"

# Omakase Ruby styling [https://github.com/rails/rubocop-rails-omakase/]
gem "rubocop-rails-omakase", require: false
