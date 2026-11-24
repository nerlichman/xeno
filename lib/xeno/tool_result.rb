# frozen_string_literal: true

module Xeno
  # The size limit on what one tool call leaves in the transcript, +config.max_tool_result_bytes+.
  # A longer result keeps its first bytes and ends with a note the model reads, so no call can
  # flood the rows every later model call, and compaction, sends again. A cap, not a transform:
  # whatever fits passes through as the tool returned it.
  module ToolResult # :nodoc:
    HINT = "Ask for a narrower query or the next page."

    module_function

    # +content+ cut to +limit+ bytes on a character boundary, followed by a note saying how much
    # was shown and the +hint+. Unchanged when it fits or +limit+ is nil.
    def clamp(content, limit = Xeno.config.max_tool_result_bytes, hint: HINT)
      text = content.to_s
      return text if limit.nil? || text.bytesize <= limit

      kept = cut(text, limit)
      "#{kept}\n\n[Truncated: #{kept.bytesize} of #{text.bytesize} bytes shown.#{" #{hint}" if hint}]"
    end

    # The longest start of +text+ within +limit+ bytes that ends on a whole character.
    def cut(text, limit)
      text.byteslice(0, limit).scrub("")
    end
  end
end
