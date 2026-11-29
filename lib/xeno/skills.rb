# frozen_string_literal: true

module Xeno
  # = Skills
  #
  # A skill is a folder of instructions the model reads only when a task needs them, in the open
  # Agent Skills format. Each folder under agent/skills/ holds a SKILL.md whose front matter names
  # and describes the skill:
  #
  #   # agent/skills/invoices/SKILL.md
  #   ---
  #   name: invoices
  #   description: Bills an order as a PDF. Use when someone asks for an invoice.
  #   ---
  #   Read references/tax_rules.md for the customer's country, then ...
  #
  # Every turn lists each skill's name and description in the system prompt. The model loads one
  # with the built-in +load_skill+ tool, which returns the instructions, or a file inside the
  # skill's folder when given a path. Skills are data: xeno never runs a skill's files.
  #
  # Parsing, validation and the folder-bound reads are RubyLLM's (RubyLLM::Skill); the tool is
  # xeno's, so a load runs through the runner like any other call.
  module Skills
    # The built-in tool the model loads a skill with. It never asks for approval.
    class LoadSkill < Xeno::Tool
      def self.tool_name = "load_skill"

      description "Load a skill's instructions, or a file inside its folder that the instructions " \
                  "mention. Pass only skill for the instructions; add file, a path relative to the " \
                  "skill's folder, to read one of its files."
      parameter :skill, description: "The name of the skill"
      parameter :file, required: false, description: "A path inside the skill's folder; leave out for the instructions"

      attr_accessor :definition

      def execute(skill:, file: nil)
        Skills.loader(definition.skills).execute(skill: skill, file: file)
      end
    end

    module_function

    # RubyLLM's loader over +skills+, a name => RubyLLM::Skill hash. Code execution is off, so
    # its texts say that a skill's scripts cannot run.
    def loader(skills)
      RubyLLM::Skill::Loader.new(skills: -> { skills.values }, code_execution: -> { false })
    end

    # The system prompt paragraph that lists +skills+, or nil when there are none.
    def listing(skills)
      loader(skills).listing if skills.any?
    end

    # Reads the skill in +folder+, which RubyLLM validates. Returns the skill, or the reason it
    # is unusable.
    def read(folder)
      file = folder.join(RubyLLM::Skill::FILE)
      return "has no #{RubyLLM::Skill::FILE}" unless file.file?

      real = Pathname(File.realpath(folder)).to_s
      unless File.realpath(file).start_with?(File.join(real, ""))
        return "#{RubyLLM::Skill::FILE} is a link to a file outside the skill's folder"
      end

      RubyLLM::Skill.new(folder)
    rescue RubyLLM::InvalidSkillError, RubyLLM::SkillNotFoundError => e
      e.message.sub(/\A.*?SKILL\.md /, "")
    end
  end
end
