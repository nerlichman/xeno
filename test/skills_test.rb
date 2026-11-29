# frozen_string_literal: true

require "test_helper"
require "xeno/info"

# agent/skills/<name>/SKILL.md: discovery and diagnostics, the prompt listing, the load_skill tool
# through the runner (supporting files, the folder boundary, the result size cap, at-most-once).
class SkillsTest < ActiveSupport::TestCase
  INVOICES = <<~MD
    ---
    name: invoices
    description: Bills an order as a PDF. Use when someone asks for an invoice.
    ---
    Read references/tax_rules.md, then bill the order.
  MD

  setup do
    @dir = Pathname(Dir.mktmpdir)
    @limit = Xeno.config.max_tool_result_bytes
  end

  teardown do
    Xeno.config.max_tool_result_bytes = @limit
    FileUtils.remove_entry(@dir)
  end

  def write(path, content)
    full = @dir.join(path)
    full.dirname.mkpath
    full.write(content)
    full
  end

  def invoices_skill
    write("skills/invoices/SKILL.md", INVOICES)
    write("skills/invoices/references/tax_rules.md", "Germany: 19 percent.")
  end

  def discover
    write("instructions.md", "You are a test agent.")
    Xeno::AgentDefinition.load(@dir, name: "test")
  end

  def definition_for(*names)
    discover.then { |definition| TestDefinition.new(skills: definition.skills.slice(*names)) }
  end

  def run_turn(turn, definition)
    Xeno::TurnRunner.new(Xeno::Turn.find(turn.id), definition: definition).run
  end

  # The model asks for each call in +calls+ in turn, then answers.
  def script_calls(*calls)
    start_fake_llm do |body|
      count = Xeno::FakeLLM.tool_result_count(body)
      if count >= calls.size
        Xeno::FakeLLM.text("done")
      else
        Xeno::FakeLLM.tool_call("load_skill", calls[count], id: "call_skill_#{count}")
      end
    end
  end

  def tool_results(session)
    session.chat.messages_association.where(role: "tool").order(:id).map(&:content)
  end

  # --- discovery and diagnostics ---

  test "discovery reads each skill folder, and the path supplies the name" do
    invoices_skill
    definition = discover

    assert_equal %w[invoices], definition.skills.keys
    assert_equal "Bills an order as a PDF. Use when someone asks for an invoice.",
                 definition.skills["invoices"].description
    assert_empty definition.diagnostics
    refute definition.tools.key?("load_skill")
  end

  test "a folder without SKILL.md, a mismatched name and a missing description are errors" do
    write("skills/empty/notes.txt", "no skill file")
    write("skills/renamed/SKILL.md", "---\nname: other\ndescription: Does a thing.\n---\nBody")
    write("skills/nodesc/SKILL.md", "---\nname: nodesc\n---\nBody")
    write("skills/nofront/SKILL.md", "Just text")
    write("skills/fine/SKILL.md", "---\nname: fine\ndescription: Works.\n---\nBody")
    errors = discover.diagnostics.select(&:error?).map(&:message)

    assert_includes errors, "skills/empty: has no SKILL.md"
    assert_includes errors.join("\n"), "skills/renamed: name \"other\" must match its folder name, renamed"
    assert_includes errors, "skills/nodesc: needs a description"
    assert(errors.any? { |message| message.start_with?("skills/nofront: must start with YAML front matter") })
    assert_equal %w[fine], discover.skills.keys, "a broken skill is left out and the rest still load"
  end

  test "a SKILL.md linked to a file outside its folder is an error" do
    outside = write("outside.md", INVOICES)
    FileUtils.mkdir_p(@dir.join("skills/invoices"))
    File.symlink(outside, @dir.join("skills/invoices/SKILL.md"))

    assert_includes discover.diagnostics.map(&:message),
                    "skills/invoices: SKILL.md is a link to a file outside the skill's folder"
  end

  test "loose files in skills/ warn, the example and dotfiles are ignored" do
    write("skills/README.md", "notes")
    write("skills/SKILL.md.example", "template")
    write("skills/.keep", "")
    diagnostics = discover.diagnostics

    assert_equal [ [ :warning, "skills/README.md: not a skill folder (want skills/<name>/SKILL.md)" ] ],
                 diagnostics.map { |d| [ d.level, d.message ] }
  end

  test "the scaffold's example is a valid skill once copied into its own folder" do
    example = File.expand_path("../lib/generators/xeno/install/templates/SKILL.md.example", __dir__)
    FileUtils.cp(example, write("skills/SKILL.md.example", "")) # as the scaffold lays it down
    assert_empty discover.diagnostics

    FileUtils.mkdir_p(@dir.join("skills/example"))
    FileUtils.cp(example, @dir.join("skills/example/SKILL.md"))
    definition = discover
    assert_empty definition.diagnostics
    assert_equal %w[example], definition.skills.keys
  end

  test "load_skill is a reserved tool name" do
    write("tools/load_skill.rb", "")
    write("instructions.md", "You are a test agent.")
    definition = Xeno::AgentDefinition.load(@dir, name: "test", resolver: ->(_) { Class.new(Xeno::Tool) })

    assert_includes definition.diagnostics.map(&:message),
                    "tools/load_skill.rb: load_skill is a built-in tool name — rename the file"
  end

  test "xeno info lists skills and flags the broken ones" do
    invoices_skill
    write("skills/broken/SKILL.md", "---\nname: broken\n---\n")
    start_fake_llm
    output = Xeno::Info.render(discover)

    assert_match(/Skills \(1 — loaded on demand with load_skill\):\n  invoices  — Bills an order as a PDF/, output)
    assert_match(/\[ERROR\] skills\/broken: needs a description/, output)
  end

  # --- the prompt ---

  test "the system prompt lists each skill's name and description, and only with skills" do
    invoices_skill
    definition = definition_for("invoices")
    prompt = definition.instructions_for

    assert_includes prompt, "You are a test agent."
    assert_includes prompt, "- invoices: Bills an order as a PDF. Use when someone asks for an invoice."
    assert_includes prompt, "load_skill"
    assert_equal "You are a test agent.", TestDefinition.new.instructions_for
  end

  # --- loading, through the runner ---

  test "a turn lists the skill, loads it, reads a supporting file and answers" do
    invoices_skill
    definition = definition_for("invoices")
    fake = script_calls({ skill: "invoices" }, { skill: "invoices", file: "references/tax_rules.md" })
    session = Xeno::Session.open!(message: "bill order 1042", definition: definition)
    turn = session.turns.sole

    assert_equal :completed, run_turn(turn, definition)

    first = fake.requests.first
    assert_includes first["tools"].map { |tool| tool.dig("function", "name") }, "load_skill"
    system = first["messages"].find { |message| message["role"] == "system" }["content"]
    assert_includes system, "- invoices: Bills an order as a PDF."
    refute_includes system, "bill the order", "the instructions load on demand, not up front"

    instructions, tax = tool_results(session)
    assert_includes instructions, "Read references/tax_rules.md, then bill the order."
    refute_includes instructions, "name: invoices", "front matter is data, not instructions"
    assert_equal "Germany: 19 percent.", tax
    assert_equal %w[completed completed], turn.actions.order(:id).map(&:status)
    assert_equal %w[load_skill load_skill], turn.actions.order(:id).map(&:tool_name)
    assert_equal "done", agent_reply(session)
  end

  test "an agent without skills has no load_skill tool" do
    fake = start_fake_llm { Xeno::FakeLLM.text("hi") }
    definition = TestDefinition.new
    session = Xeno::Session.open!(message: "hello", definition: definition)
    run_turn(session.turns.sole, definition)

    refute_includes fake.requests.first["tools"].to_a.map { |tool| tool.dig("function", "name") }, "load_skill"
  end

  test "loading never asks for approval" do
    invoices_skill
    definition = definition_for("invoices")
    script_calls({ skill: "invoices" })
    session = Xeno::Session.open!(message: "bill", definition: definition)

    assert_equal :completed, run_turn(session.turns.sole, definition)
    assert_equal 0, session.events.where(event_type: "interaction.opened").count
  end

  test "an unknown skill and an unknown file come back as errors the model can read" do
    invoices_skill
    definition = definition_for("invoices")
    script_calls({ skill: "nope" }, { skill: "invoices", file: "references/missing.md" })
    session = Xeno::Session.open!(message: "bill", definition: definition)

    assert_equal :completed, run_turn(session.turns.sole, definition)
    unknown, missing = tool_results(session)
    assert_equal({ "error" => "No skill named nope. Skills: invoices" }, JSON.parse(unknown))
    assert_equal({ "error" => "The invoices skill has no file references/missing.md" }, JSON.parse(missing))
  end

  # --- the folder boundary ---

  test "reads stay inside the skill's folder: traversal, absolute paths and links out are refused" do
    invoices_skill
    secret = write("secret.txt", "TOP SECRET")
    File.symlink(secret, @dir.join("skills/invoices/references/leak.txt"))
    File.symlink(@dir.join("skills"), @dir.join("skills/invoices/references/up"))
    write("skills/other/SKILL.md", "---\nname: other\ndescription: Another skill.\n---\nOther body")
    definition = definition_for("invoices")
    paths = [ "../../secret.txt", "../other/SKILL.md", secret.to_s, "references/leak.txt",
              "references/up/other/SKILL.md", "references/../../../secret.txt" ]
    script_calls(*paths.map { |path| { skill: "invoices", file: path } })
    session = Xeno::Session.open!(message: "bill", definition: definition)

    assert_equal :completed, run_turn(session.turns.sole, definition)
    results = tool_results(session)
    assert_equal paths.size, results.size
    results.each do |result|
      assert_match(/is not a path inside the invoices skill/, JSON.parse(result)["error"])
      refute_match(/TOP SECRET|Other body/, result)
    end
  end

  test "a skill given a path to its own SKILL.md or a folder gets a plain answer" do
    invoices_skill
    definition = definition_for("invoices")
    script_calls({ skill: "invoices", file: "SKILL.md" }, { skill: "invoices", file: "references" })
    session = Xeno::Session.open!(message: "bill", definition: definition)

    assert_equal :completed, run_turn(session.turns.sole, definition)
    whole, folder = tool_results(session)
    assert_includes whole, "bill the order"
    assert_equal({ "error" => "references is a folder holding: tax_rules.md" }, JSON.parse(folder))
  end

  test "a loaded skill is cut at max_tool_result_bytes like any tool result" do
    invoices_skill
    write("skills/invoices/references/big.md", "x" * 5_000)
    definition = definition_for("invoices")
    Xeno.config.max_tool_result_bytes = 1_000
    script_calls({ skill: "invoices", file: "references/big.md" })
    session = Xeno::Session.open!(message: "bill", definition: definition)

    assert_equal :completed, run_turn(session.turns.sole, definition)
    assert_match(/\[Truncated: 1000 of 5000 bytes shown\./, tool_results(session).sole)
  end

  # --- at most once ---

  test "a recorded load replays without reading the skill again" do
    skill_file = write("skills/invoices/SKILL.md", INVOICES)
    definition = definition_for("invoices")
    script_calls({ skill: "invoices" })
    session = Xeno::Session.open!(message: "bill", definition: definition)
    turn = session.turns.sole
    assert_equal :completed, run_turn(turn, definition)
    recorded = tool_results(session).sole

    # A crash after the action committed but before the answer: the transcript lost its tail.
    skill_file.write(INVOICES.sub("bill the order", "do something else"))
    session.chat.messages_association.order(:id).last(2).each(&:destroy!)
    Xeno::Turn.where(id: turn.id).update_all(status: "pending")

    assert_equal :completed, run_turn(turn, definition)
    assert_equal 1, turn.actions.count, "no second load action"
    assert_equal [ recorded ], tool_results(session), "the recorded result is injected, never re-read"
  end

  test "a load that started and recorded nothing reads as interrupted and is not repeated" do
    invoices_skill
    definition = definition_for("invoices")
    script_calls({ skill: "invoices" })
    session = Xeno::Session.open!(message: "bill", definition: definition)
    turn = session.turns.sole
    reads = 0
    crash = Class.new(Exception) # rubocop:disable Lint/InheritException
    original = Xeno::Skills.method(:loader)
    Xeno::Skills.define_singleton_method(:loader) { |skills| (reads += 1) && raise(crash) && original.call(skills) }

    assert_raises(crash) { run_turn(turn, definition) }
    Xeno::Skills.define_singleton_method(:loader, original)
    turn.update_columns(heartbeat_at: 1.hour.ago)

    assert_equal :completed, run_turn(turn, definition)
    assert_equal 1, reads
    assert_equal "interrupted", turn.actions.sole.status
  end
end
