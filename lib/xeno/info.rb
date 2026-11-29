# frozen_string_literal: true

module Xeno
  # Renders the resolved agent for `rake xeno:info` — the discovery diagnostics surface.
  module Info
    module_function

    def render(definition = Xeno.definition)
      lines = []
      lines << "Agent: #{definition.name}"
      lines << "Root:  #{definition.root}"
      lines << "Model: #{definition.config.resolved_model}#{format_options(definition.config.model_options)}"
      lines << ""

      dynamic_suffix = definition.dynamic_instructions? ? " + dynamic (instructions.rb, resolved per turn)" : ""
      if definition.instructions
        preview = definition.instructions.strip.lines.first&.strip
        lines << "Instructions: instructions.md (#{definition.instructions.bytesize} bytes)#{dynamic_suffix} — #{preview}"
      elsif definition.dynamic_instructions?
        lines << "Instructions: dynamic only (instructions.rb, resolved per turn)"
      else
        lines << "Instructions: MISSING"
      end

      lines << ""
      lines << "Tools (#{definition.tools.size}):"
      if definition.tools.any?
        width = definition.tools.keys.map(&:length).max
        definition.tools.each do |tool_name, klass|
          lines << "  #{tool_name.ljust(width)}  #{klass.name}  — #{klass.description || '(no description)'}"
        end
      else
        lines << "  (none — add agent/tools/*.rb)"
      end

      if definition.connections.any?
        lines << ""
        lines << "Connections (#{definition.connections.size} — remote tools via connection_search/connection_call):"
        width = definition.connections.keys.map(&:length).max
        definition.connections.each do |connection_name, connection|
          surface =
            if connection.allow then "allow: #{connection.allow.join(', ')}"
            elsif connection.block then "block: #{connection.block.join(', ')}"
            else "full surface"
            end
          lines << "  #{connection_name.ljust(width)}  #{connection.transport}  approval: #{connection.approval.is_a?(Proc) ? 'lambda' : connection.approval}  (#{surface})  — #{connection.description}"
        end
      end

      if definition.skills.any?
        lines << ""
        lines << "Skills (#{definition.skills.size} — loaded on demand with load_skill):"
        width = definition.skills.keys.map(&:length).max
        definition.skills.each do |skill_name, skill|
          lines << "  #{skill_name.ljust(width)}  — #{skill.description.lines.first.strip}"
        end
      end

      if definition.memories.any?
        lines << ""
        lines << "Memory (#{definition.memories.size} — recalled before each model call, read and written with <slot>__remember/forget/search):"
        width = definition.memories.keys.map(&:length).max
        definition.memories.each do |slot_name, slot|
          about = slot.description.to_s.lines.first&.strip
          lines << "  #{slot_name.ljust(width)}  #{slot.scope}  #{record_count(slot)}#{" — #{about}" if about.present?}"
        end
      end

      if definition.schedules.any?
        lines << ""
        lines << "Schedules (#{definition.schedules.size}):"
        width = definition.schedules.keys.map(&:length).max
        definition.schedules.each do |schedule_name, schedule|
          target = " -> #{schedule.deliver_to}" if schedule.deliver_to
          lines << "  #{schedule_name.ljust(width)}  #{schedule.cron}#{target}  — #{schedule.prompt.lines.first&.strip}"
        end
      end

      if definition.channels.any?
        lines << ""
        lines << "Channels (#{definition.channels.size} + http built-in):"
        definition.channels.each_key do |channel_name|
          lines << "  #{channel_name}"
        end
      end

      if definition.respond_to?(:hooks) && definition.hooks.any?
        lines << ""
        lines << "Hooks (observe-only, at-least-once):"
        definition.hooks.each do |event_type, handlers|
          lines << "  #{event_type}  — #{handlers.size} handler#{'s' if handlers.size > 1}"
        end
      end

      diagnostics = definition.diagnostics.map { |diag| "[#{diag.level.upcase}] #{diag.message}" }
      provider_hint = ProviderSetup.hint(definition)
      diagnostics << "[WARNING] #{provider_hint}" if provider_hint
      if diagnostics.any?
        lines << ""
        lines << "Diagnostics:"
        diagnostics.each { |line| lines << "  #{line}" }
      end

      lines.join("\n")
    end

    # How many records a slot holds across all its scopes. The table may not exist yet.
    def record_count(slot)
      count = Memory.where(slot: slot.name).count
      "#{count} #{'record'.pluralize(count)}"
    rescue ActiveRecord::ActiveRecordError
      "records unavailable (is xeno_memories migrated?)"
    end

    def format_options(options)
      options.empty? ? "" : " #{options.inspect}"
    end
  end
end
