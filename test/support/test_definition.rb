# frozen_string_literal: true

# A hand-built agent definition for runtime tests: fake-model over the
# FakeLLM server, tools injected per test.
class TestDefinition
  attr_reader :config, :tools, :instructions, :name, :diagnostics

  def initialize(tools: {}, instructions: "You are a test agent.", model: "fake-model",
                 model_options: { provider: :ollama, assume_model_exists: true },
                 dynamic_instructions: nil, hooks: {}, connections: {}, skills: {}, memories: {})
    @config = Xeno::AgentConfig.new
    @config.model(model, **model_options)
    @tools = tools
    @instructions = instructions
    @dynamic_instructions = dynamic_instructions
    @hooks = hooks
    @connections = connections
    @skills = skills
    @memories = memories
    @name = "test"
    @diagnostics = []
  end

  attr_reader :hooks, :connections, :skills, :memories

  def tool_classes = tools.values
  def memory_tools = memories.values.map(&:tools).reduce({}, :merge)
  def errors? = false
  def dynamic_instructions? = !@dynamic_instructions.nil?

  def instructions_for(session: nil, principal: session&.principal)
    parts = [ @instructions ]
    if @dynamic_instructions
      context = Xeno::AgentDefinition::InstructionContext.new(session: session, principal: principal)
      parts << @dynamic_instructions.call(context).to_s
    end
    parts << Xeno::Skills.listing(@skills)
    parts.compact.map(&:strip).reject(&:empty?).join("\n\n").presence
  end
end
