# frozen_string_literal: true

require "mcp"
require "json_schemer"
require "timeout"

module Xeno
  # = Connections
  #
  # A connection declares a remote MCP server whose tools the agent can discover and call.
  # Each connection is a file under agent/connections/, named after the connection:
  #
  #   # agent/connections/linear.rb
  #   Xeno.connection :linear do
  #     description "Linear workspace: issues, projects, cycles, and comments."
  #     transport :http, url: "https://mcp.linear.app/mcp"
  #     headers { { "Authorization" => "Bearer #{ENV.fetch('LINEAR_TOKEN')}" } }
  #     allow %w[search_issues get_issue create_comment]
  #     approval :once
  #   end
  #
  # Remote tools do not join the model's toolset. The model finds them with the built-in
  # connection_search tool — the +description+ is what it searches, so write it for the model —
  # and runs them with connection_call under the name <connection>__<tool>.
  #
  # Nothing about a connection is serialized: the client lives per process, connects on first
  # use, and a resumed session in a fresh process re-discovers and reconnects on its own.
  class Connection
    SEPARATOR = "__"

    # MCP's naming rule for tools. A name is metadata the card and the approval record show, so
    # anything else is skipped at discovery.
    TOOL_NAME = /\A[A-Za-z0-9_.-]{1,128}\z/

    # The errors of an HTTP connection that never opened, so its request never reached the server.
    UNOPENED = [
      Errno::ECONNREFUSED, Errno::EHOSTUNREACH, Errno::ENETUNREACH, Errno::EADDRNOTAVAIL, SocketError, Net::OpenTimeout
    ].freeze

    # The SDK's stdio transport, sending one request at a time and marking a request that failed
    # before its line was written: the server never saw it. The SDK yields once the line is written.
    class StdioTransport < MCP::Client::Stdio # :nodoc:
      class Unsent < MCP::Client::RequestHandlerError; end
      class Busy < Unsent; end

      def initialize(**)
        super
        @idle = Thread::Queue.new([ true ])
      end

      # The SDK's read loop skips answers to other requests, so two requests in flight could each
      # lose theirs: a request waits for the one before it, up to the read timeout. A request left
      # without its answer closes the server, which may still be running it.
      def send_request(request:)
        unless @idle.pop(timeout: @read_timeout)
          raise Busy.new("Timed out waiting for the server's previous call to finish, so this call was not sent",
                         request, error_type: :internal_error)
        end

        written = false
        begin
          raise MCP::Client::RequestHandlerError.new("Server process was closed", request) unless connected?

          super do
            written = true
            yield if block_given?
          end
        rescue IOError => e
          raise MCP::Client::RequestHandlerError.new("Server connection closed during the call", request,
                                                     error_type: :internal_error, original_error: e)
        rescue MCP::Client::RequestHandlerError => e
          raise Unsent.new(e.message, e.request, error_type: e.error_type, original_error: e.original_error) unless written

          close
          raise
        ensure
          @idle << true
        end
      end
    end

    # One remote tool as discovered and admitted: bare and qualified names, the model-facing
    # description, and the server's JSON Schema (passed to the model verbatim).
    DiscoveredTool = Struct.new(:connection_name, :name, :description, :input_schema, keyword_init: true) do
      def qualified_name = "#{connection_name}#{SEPARATOR}#{name}"
    end

    attr_reader :name

    def initialize(name, &block)
      @name = name.to_s
      @description = nil
      @transport_kind = nil
      @transport_options = {}
      @headers_block = nil
      @auth_block = nil
      @allow = nil
      @block = nil
      @approval = nil
      @approvers = nil
      instance_eval(&block) if block
    end

    # The model-facing routing signal: connection_search matches against it, so it should say
    # what the server offers in the model's terms. Required.
    def description(text = nil)
      @description = text unless text.nil?
      @description
    end

    # Where the server lives:
    #
    #   transport :http, url: "https://mcp.example.com/mcp"
    #   transport :stdio, command: ["npx", "-y", "@example/mcp-server"]
    #
    # +:http+ waits up to +timeout:+ seconds for each response (default 30) and +open_timeout:+
    # seconds to open each TCP connection (default 10).
    #
    # +:stdio+ spawns the command as a child of this process; it dies with the process, which is
    # exactly right — a parked session holds no connection. The child sees only the variables in
    # +env:+ plus a few basics such as PATH and HOME; +inherit_env: true+ hands it this process's
    # whole environment. +read_timeout:+ bounds each response (default 30 seconds). Calls take
    # turns, one in flight at a time, and a call waits up to +read_timeout+ for its turn.
    #
    # Either way +connect_timeout:+ bounds the whole connect, handshake included (default 30
    # seconds).
    def transport(kind = nil, **options)
      unless kind.nil?
        @transport_kind = kind.to_sym
        @transport_options = options
      end
      @transport_kind
    end

    # A block returning extra HTTP headers, resolved fresh on every connection attempt and never
    # persisted, logged, or shown to the model:
    #
    #   headers { { "Authorization" => "Bearer #{ENV.fetch('TOKEN')}" } }
    #
    def headers(&block)
      @headers_block = block if block
      @headers_block
    end

    # A block returning a bearer token (usually from ENV), sent as the Authorization header.
    # Same resolution rules as +headers+; the two compose, +auth+ winning on Authorization.
    def auth(&block)
      @auth_block = block if block
      @auth_block
    end

    # The only remote tools admitted, by bare name. Prefer this to +block+: the smallest
    # surface that works is the safest. Exactly one of allow/block may be declared.
    def allow(names = nil)
      @allow = Array(names).map(&:to_s) unless names.nil?
      @allow
    end

    # Remote tools excluded by bare name; everything else is admitted.
    def block(names = nil)
      @block = Array(names).map(&:to_s) unless names.nil?
      @block
    end

    # The approval policy gating every call through this connection, in the authored-tool shape:
    # :never, :once, :always, or a lambda receiving an ApprovalContext whose tool_name is the
    # qualified name and whose arguments are the model-authored arguments. The lambda may return
    # :approve or :deny to decide without a human, or truthy/falsy to park/skip the gate.
    #
    # Defaults to :always — remote tools are someone else's code; a connection opts into less.
    def approval(policy = nil)
      @approval = policy unless policy.nil?
      @approval || :always
    end

    # Who may answer this connection's approvals, as Xeno::Tool.approvers: a lambda receiving
    # an ApprovalContext with the qualified tool name and the +responder+. It replaces the default
    # rule. Without one, only the requester answers.
    def approvers(policy = nil)
      unless policy.nil?
        raise ArgumentError, "approvers takes a lambda" unless policy.respond_to?(:call)

        @approvers = policy
      end
      @approvers
    end

    # Declaration problems that stop this connection from loading (surfaced as boot diagnostics).
    def problems
      problems = []
      problems << "description is required (connection_search routes on it)" if @description.to_s.strip.empty?
      problems.concat(transport_problems)
      problems << "declare allow OR block, not both" if @allow && @block
      problems
    end

    def warnings
      if @allow.nil? && @block.nil?
        [ "no allow/block list — every remote tool is exposed; prefer an allow list" ]
      else
        []
      end
    end

    # -- runtime -------------------------------------------------------------------------------

    # The admitted remote tools, discovered on first use in this process and memoized. Tools
    # whose name breaks MCP's naming rule or whose schema fails JSON Schema meta-validation are
    # skipped with a warning — a foreign server's garbage must not become a provider 400 or a
    # line on an approval card.
    def tools
      Connections.pool.tools(self)
    end

    def find_tool(bare_name)
      tools.find { |tool| tool.name == bare_name }
    end

    # Calls a remote tool and returns model-readable content. A call that never reached the server
    # (a stale client) drops the client and retries once on a fresh connection; a failed connect,
    # and a stdio call whose wait for its turn ran out, raise at once: connection_call converts
    # them into an error tool result. A call that may have reached the server, one that timed out
    # or broke off, raises Xeno::OutcomeUnknown and is never sent again, since the server may have
    # run it.
    def call_tool(bare_name, arguments)
      format_result(send_call(bare_name, arguments, retry_stale: true))
    end

    def discover_tools(client) # :nodoc: called by the pool under its lock
      client.tools.filter_map do |tool|
        unless tool.name.is_a?(String) && tool.name.match?(TOOL_NAME)
          Rails.logger.warn "xeno: connection #{name}: tool #{tool.name.to_s[0, 140].inspect} has an invalid name — skipped"
          next
        end
        next unless admitted?(tool.name)

        unless valid_schema?(tool.input_schema)
          Rails.logger.warn "xeno: connection #{name}: tool #{tool.name} has an invalid schema — skipped"
          next
        end

        DiscoveredTool.new(
          connection_name: name, name: tool.name,
          description: tool.description.to_s, input_schema: tool.input_schema
        )
      end
    end

    # A connected client. A failed connect closes its transport, so a stdio child spawned for it
    # does not outlive the attempt.
    def build_client # :nodoc:
      transport = build_transport
      MCP::Client.new(transport: transport).tap { |client| connect(client) }
    rescue StandardError => e
      begin
        transport&.close
      rescue StandardError
        nil
      end
      raise e
    end

    # The pool rebuilds the client when the declaration changed underneath it (dev reload).
    def fingerprint # :nodoc:
      [ @transport_kind, @transport_options ]
    end

    private

    def build_transport
      case @transport_kind
      when :http
        timeout = @transport_options.fetch(:timeout, 30)
        open_timeout = @transport_options.fetch(:open_timeout, 10)
        MCP::Client::HTTP.new(url: @transport_options[:url], headers: resolved_headers) do |faraday|
          faraday.options.timeout = timeout
          faraday.options.open_timeout = open_timeout
        end
      when :stdio
        command = Array(@transport_options[:command]).map(&:to_s)
        StdioTransport.new(
          command: command.first, args: command.drop(1),
          env: @transport_options[:env], inherit_env: @transport_options.fetch(:inherit_env, false),
          read_timeout: @transport_options.fetch(:read_timeout, 30)
        )
      end
    end

    # The SDK's handshake asks twice (a discovery probe, then initialize), each bounded by the read
    # timeout; connect_timeout bounds the two together.
    def connect(client)
      seconds = @transport_options.fetch(:connect_timeout, 30)
      Timeout.timeout(seconds) { client.connect }
    rescue Timeout::Error => e
      raise MCP::Client::RequestHandlerError.new("Timed out connecting after #{seconds} seconds",
                                                 { method: "initialize" }, original_error: e)
    end

    def send_call(bare_name, arguments, retry_stale:)
      client = Connections.pool.client(self)
      begin
        client.call_tool(name: bare_name, arguments: arguments)
      rescue MCP::Client::RequestHandlerError => e
        if reached_server?(e)
          # The transport closed a stdio server left without its answer; the next call starts a fresh one.
          Connections.pool.drop(name, client) if client.transport.is_a?(MCP::Client::Stdio)
          raise Xeno::OutcomeUnknown, [ e.message, e.original_error&.message ].compact.join(": ")
        end
        # A fresh connection would mean closing the busy one, under the call it is running.
        raise if !retry_stale || e.is_a?(StdioTransport::Busy)

        Connections.pool.drop(name, client)
        send_call(bare_name, arguments, retry_stale: false)
      end
    end

    # Whether a failed call may have reached the server and run there. It did not when its request
    # never left (a stdio line never written, an HTTP connection that never opened) or the server
    # turned it away (an HTTP 4xx). Anything else may have: a timeout, a connection that broke, a
    # 5xx, an answer the client could not read.
    def reached_server?(error)
      return false if error.is_a?(StdioTransport::Unsent)

      case (cause = error.original_error)
      when Faraday::ClientError, Faraday::SSLError then false
      when Faraday::ConnectionFailed then UNOPENED.none? { |kind| cause.wrapped_exception.is_a?(kind) }
      else true
      end
    end

    def transport_problems
      case @transport_kind
      when :http
        @transport_options[:url].to_s.empty? ? [ "transport :http needs url:" ] : []
      when :stdio
        Array(@transport_options[:command]).empty? ? [ "transport :stdio needs command:" ] : []
      when nil
        [ "transport is required (:http, url: … or :stdio, command: […])" ]
      else
        [ "unknown transport #{@transport_kind.inspect} (want :http or :stdio)" ]
      end
    end

    def admitted?(bare_name)
      return @allow.include?(bare_name) if @allow
      return !@block.include?(bare_name) if @block

      true
    end

    def valid_schema?(schema)
      schema.is_a?(Hash) && JSONSchemer.valid_schema?(schema)
    rescue StandardError
      false
    end

    # Secrets resolve fresh per connection attempt and live only in the transport.
    def resolved_headers
      headers = @headers_block ? @headers_block.call.to_h : {}
      headers = headers.merge("Authorization" => "Bearer #{@auth_block.call}") if @auth_block
      headers
    end

    # The result content, flattened for the model: text parts joined, anything else as JSON.
    # A server-declared error (isError) becomes an error payload the model can read.
    def format_result(response)
      result = response.is_a?(Hash) ? (response["result"] || {}) : {}
      content = Array(result["content"]).map { |part| part["text"] || part.to_json }.join("\n")
      content = JSON.generate(result["structuredContent"]) if content.empty? && result["structuredContent"]

      return { error: content.presence || "tool error" } if result["isError"]

      content.presence || JSON.generate(result)
    end
  end
end
