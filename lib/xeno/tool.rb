# frozen_string_literal: true

module Xeno
  # = Tools
  #
  # A tool is something the agent can do besides talk: look up an order, charge a card, file a
  # ticket. Each tool is a class under agent/tools/, and the model decides when to call it based
  # on the description and parameters you declare:
  #
  #   # agent/tools/get_weather.rb
  #   class Xeno::Tools::GetWeather < Xeno::Tool
  #     description "Return current weather for a city."
  #     parameter :city, description: "City name"
  #
  #     def execute(city:)
  #       { city: city, condition: "Sunny" }
  #     end
  #   end
  #
  # The file name is the tool's name on the wire — get_weather.rb is callable as get_weather — and
  # whatever execute returns becomes the tool result the model reads next.
  #
  # Beyond a plain RubyLLM::Tool, a xeno tool runs inside a durable session: it can keep working
  # state in #state, see the #session it runs in, and declare an ::approval policy so a human
  # signs off before anything irreversible happens.
  class Tool < RubyLLM::Tool
    class << self
      # The runtime name the model calls this tool by, taken from the path:
      # agent/tools/get_weather.rb defines Xeno::Tools::GetWeather, and the demodulized class name
      # matches the file basename. No suffix stripping: a charge_card_tool.rb must stay callable as
      # charge_card_tool or the slug-keyed approval lookup misses.
      def tool_name
        name.demodulize.underscore
      end

      # The human-in-the-loop gate. Gate anything irreversible or externally visible.
      #
      #   approval :never    # default: runs without asking
      #   approval :once     # asks until approved, then later calls run, whatever their arguments
      #   approval :always   # asks on every call
      #   approval ->(ctx) { ctx.principal&.dig("role") != "admin" }
      #
      # +:once+ follows the latest answer in the session: a denial makes the next call ask again.
      # The lambda receives an ApprovalContext (session, turn, tool_name, arguments, and the
      # turn's principal); truthy means approval is required.
      def approval(policy = nil)
        @approval = policy unless policy.nil?
        return @approval if defined?(@approval) && @approval

        superclass.respond_to?(:approval) ? superclass.approval : :never
      end

      def approval_declared? # :nodoc:
        (defined?(@approval) && !@approval.nil?) ||
          (superclass.respond_to?(:approval_declared?) && superclass.approval_declared?)
      end

      # Who may answer this tool's approvals. Without this, only the requester, the person whose
      # message started the turn that asked for the call, may approve or deny it. With it, the
      # lambda alone decides: a truthy return lets the responder answer, and the requester is
      # allowed only if the lambda says so.
      #
      #   approvers ->(ctx) { ctx.responder&.dig("user_id").in?(%w[U012AB3CD U045EF6GH]) }
      #
      # The lambda receives an ApprovalContext whose +responder+ is the principal answering and
      # whose +principal+ is the requester. It runs for approvals and denials alike, and one that
      # raises refuses.
      def approvers(policy = nil)
        unless policy.nil?
          raise ArgumentError, "approvers takes a lambda" unless policy.respond_to?(:call)

          @approvers = policy
        end
        return @approvers if defined?(@approvers) && @approvers

        superclass.respond_to?(:approvers) ? superclass.approvers : nil
      end

      # How a call to this tool reads on an approval card, one line. The default shows the tool
      # name and the raw arguments; override it to say what the call means:
      #
      #   def self.label(arguments)
      #     "Charge $#{arguments[:amount_cents].to_i / 100.0} to the card on file"
      #   end
      #
      # +arguments+ has indifferent access. The label is advisory — the arguments stay the record
      # of what was approved.
      def label(arguments)
        "#{tool_name}(#{arguments.to_json})"
      end

      # Text showing what this call is about to do, shown under the label on approval cards as
      # written: cards never format it, so markup and fences show literally. nil (the default)
      # means there is nothing to preview:
      #
      #   def self.preview(arguments)
      #     "```diff\n-#{arguments[:old]}\n+#{arguments[:new]}\n```"
      #   end
      #
      def preview(_arguments)
        nil
      end
    end

    # The session this call is running in — set by the runner before `call`. nil when the tool is
    # exercised outside a session (unit tests calling `Tool.new.call` directly).
    attr_accessor :session

    # Who this call runs as: the sender of the message that started the turn, which in a shared
    # Slack thread need not be whoever started the session (+session.principal+). Scope queries
    # and authorize with it. nil outside a session and in single-tenant mode.
    attr_accessor :principal

    # The session-scoped KV store: JSON-typed values that survive restarts, never cross sessions,
    # and are cleared by reset. Working state, not long-term memory.
    #
    #   def execute(city:)
    #     searches = state.get("searches").to_i + 1
    #     state.update("searches" => searches, "last_city" => city)
    #     ...
    #   end
    def state
      raise Xeno::Error, "session state is only available while running inside a session" unless session

      session.state
    end
  end
end
