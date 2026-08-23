# frozen_string_literal: true

# The suite's fake model IS the public one (lib/xeno/test_helper/fake_llm.rb) — the gem
# dogfoods its own test helpers. The bare constant stays for the suite's existing scripts.
# The load-path line keeps this requirable by plain `ruby` (script/demo_fake_llm.rb runs
# outside bundler).
$LOAD_PATH.unshift(File.expand_path("../../lib", __dir__)) unless defined?(Xeno::FakeLLM)
require "xeno/test_helper/fake_llm"

FakeLLM = Xeno::FakeLLM
