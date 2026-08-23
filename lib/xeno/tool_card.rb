# frozen_string_literal: true

module Xeno
  # The human-facing rendering of one requested tool call: a one-line label and an optional
  # markdown preview, built from the tool's own ::label/::preview. Approval surfaces (the dev
  # UI, Slack cards) render cards; the stored arguments stay the record of what was approved.
  #
  # Rendering is defensive: output is clamped here, an unknown tool or a raising label degrades
  # to the default name-plus-arguments line, and escaping is the renderer's job.
  class ToolCard
    LABEL_LIMIT = 140
    PREVIEW_LIMIT = 2_000

    attr_reader :label, :preview

    def self.for(tool_name, arguments, definition: Xeno.definition)
      args = (arguments || {}).with_indifferent_access
      tool_class = definition.tools[tool_name.to_s]

      label = ask(tool_class, :label, args, tool_name)
      label = "#{tool_name}(#{args.to_json})" if label.blank?
      new(label: clamp_line(label), preview: clamp_block(ask(tool_class, :preview, args, tool_name)))
    end

    # A card must never break the surface that renders it.
    def self.ask(tool_class, question, args, tool_name)
      return nil unless tool_class.respond_to?(question)

      tool_class.public_send(question, args)
    rescue StandardError => e
      Rails.logger.warn "xeno: #{tool_name}.#{question} raised #{e.class}: #{e.message} — using the default rendering"
      nil
    end
    private_class_method :ask

    def self.clamp_line(text)
      line = text.to_s.gsub(/\s+/, " ").strip
      line.length > LABEL_LIMIT ? "#{line[0, LABEL_LIMIT - 1]}…" : line
    end

    def self.clamp_block(text)
      return nil if text.blank?

      text.length > PREVIEW_LIMIT ? "#{text[0, PREVIEW_LIMIT]}\n… (preview clamped)" : text
    end

    def initialize(label:, preview:)
      @label = label
      @preview = preview
    end
  end
end
