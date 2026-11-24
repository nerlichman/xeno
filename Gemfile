# frozen_string_literal: true

source "https://rubygems.org"

# Specify your gem's dependencies in xeno.gemspec.
gemspec

gem "puma"

gem "sqlite3"

# Postgres portability run: DATABASE_URL=postgres://... bin/rails test
# (the H3 savepoint semantics only bite on PG; see test/append_savepoint_test.rb).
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
