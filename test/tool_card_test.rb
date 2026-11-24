# frozen_string_literal: true

require "test_helper"

class ToolCardTest < ActiveSupport::TestCase
  class PlainTool < Xeno::Tool
    def self.tool_name = "plain_tool"
    def execute = nil
  end

  class LabeledTool < Xeno::Tool
    def self.tool_name = "labeled_tool"
    def self.label(arguments) = "Charge $#{arguments[:amount_cents].to_i / 100.0}"
    def self.preview(arguments) = "```\ncharge #{arguments[:amount_cents]}\n```"
    def execute = nil
  end

  class RaisingTool < Xeno::Tool
    def self.tool_name = "raising_tool"
    def self.label(_arguments) = raise("boom")
    def self.preview(_arguments) = raise("boom")
    def execute = nil
  end

  def definition_with(tools)
    TestDefinition.new(tools: tools)
  end

  test "the default card is the tool name and the raw arguments" do
    card = Xeno::ToolCard.for("plain_tool", { "a" => 1 }, definition: definition_with("plain_tool" => PlainTool))
    assert_equal %(plain_tool({"a":1})), card.label
    assert_nil card.preview
  end

  test "an overridden label and preview carry through, with indifferent access" do
    card = Xeno::ToolCard.for("labeled_tool", { "amount_cents" => 150 },
                              definition: definition_with("labeled_tool" => LabeledTool))
    assert_equal "Charge $1.5", card.label
    assert_includes card.preview, "charge 150"
  end

  test "an unknown tool degrades to the default rendering" do
    card = Xeno::ToolCard.for("mystery", { "x" => true }, definition: definition_with({}))
    assert_equal %(mystery({"x":true})), card.label
    assert_nil card.preview
  end

  test "a raising label or preview degrades instead of breaking the card" do
    card = Xeno::ToolCard.for("raising_tool", { "a" => 1 },
                              definition: definition_with("raising_tool" => RaisingTool))
    assert_equal %(raising_tool({"a":1})), card.label
    assert_nil card.preview
  end

  test "labels are clamped to one line and a bounded length" do
    long = LabeledTool.dup
    long.define_singleton_method(:label) { |_args| "line one\nline two #{'x' * 300}" }
    card = Xeno::ToolCard.for("labeled_tool", {}, definition: definition_with("labeled_tool" => long))
    assert_no_match(/\n/, card.label)
    assert_operator card.label.length, :<=, Xeno::ToolCard::LABEL_LIMIT
    assert card.label.end_with?("…")
  end

  test "previews are clamped to a bounded length" do
    big = LabeledTool.dup
    big.define_singleton_method(:preview) { |_args| "y" * 5_000 }
    card = Xeno::ToolCard.for("labeled_tool", {}, definition: definition_with("labeled_tool" => big))
    assert_operator card.preview.length, :<=, Xeno::ToolCard::PREVIEW_LIMIT + 25
    assert card.preview.end_with?("… (preview clamped)")
  end

  test "a :once card says the approval covers later calls of the tool, whatever their arguments" do
    once_tool = Class.new(PlainTool) { approval :once }
    card = Xeno::ToolCard.for("plain_tool", { "a" => 1 }, definition: definition_with("plain_tool" => once_tool))
    assert_equal "Approving also lets later plain_tool calls in this session run without asking, " \
                 "whatever their arguments.", card.scope

    always_tool = Class.new(PlainTool) { approval :always }
    assert_nil Xeno::ToolCard.for("plain_tool", {}, definition: definition_with("plain_tool" => always_tool)).scope
  end

  test "a connection card names the scope when the connection approves :once" do
    connection = Xeno::Connection.new(:billing) { approval :once }
    definition = TestDefinition.new(connections: { "billing" => connection })
    card = Xeno::ToolCard.for("billing__charge", { "amount_cents" => 5 }, definition: definition)
    assert_match(/later billing__charge calls in this session run without asking/, card.scope)
  end

  test "nil arguments render as an empty argument hash" do
    card = Xeno::ToolCard.for("plain_tool", nil, definition: definition_with("plain_tool" => PlainTool))
    assert_equal "plain_tool({})", card.label
  end
end
