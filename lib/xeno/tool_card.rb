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
      return connection_card(tool_name, args) if tool_class.nil? && connection_tool?(tool_name, definition)

      label = ask(tool_class, :label, args, tool_name)
      label = "#{tool_name}(#{args.to_json})" if label.blank?
      new(label: clamp_line(label), preview: clamp_block(ask(tool_class, :preview, args, tool_name)))
    end

    # Remote tools have no authored class; matching is by declared connection name only — a card
    # must never open a network connection.
    def self.connection_tool?(tool_name, definition)
      definition.respond_to?(:connections) &&
        definition.connections.keys.any? { |name| tool_name.to_s.start_with?("#{name}#{Connection::SEPARATOR}") }
    end
    private_class_method :connection_tool?

    # The generic MCP card: the qualified name with the first scalar arguments, and the full
    # arguments pretty-printed as the preview.
    def self.connection_card(tool_name, args)
      scalars = args.reject { |_k, v| v.is_a?(Hash) || v.is_a?(Array) }
                    .first(2).map { |key, value| "#{key}: #{value.inspect}" }.join(", ")
      new(
        label: clamp_line("#{tool_name}(#{scalars})"),
        preview: clamp_block("```json\n#{JSON.pretty_generate(args)}\n```")
      )
    end
    private_class_method :connection_card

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
