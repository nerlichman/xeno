# frozen_string_literal: true

# An MCP stdio server that reads every request and never answers, for tests of what a hung
# server costs. Any arguments are ignored: tests pass a marker to find the process by.
$stdin.each_line { nil }
