# frozen_string_literal: true

# The suite's fake Slack IS the public one (lib/xeno/test_helper/fake_slack.rb), as with FakeLLM.
$LOAD_PATH.unshift(File.expand_path("../../lib", __dir__)) unless defined?(Xeno::FakeSlack)
require "xeno/test_helper/fake_slack"

FakeSlack = Xeno::FakeSlack
