# frozen_string_literal: true

module Xeno
  # The runtime behind MCP connections: the process-wide client pool and the two framework
  # tools the model uses — connection_search to discover remote tools, connection_call to run
  # one. Remote tools never join the toolset directly; discovery keeps the context small no
  # matter how many connections an agent declares.
  module Connections
    # Clients and discovered tool lists live per process, keyed by connection name — nothing is
    # serialized into durable state, so a resume in a fresh process reconnects on first use.
    # Each connection connects and discovers under its own lock, so one slow server never holds
    # up another and a stdio server is never spawned twice. A failed connect or discovery is
    # remembered for FAILURE_TTL seconds: until then the connection raises the same error at
    # once, so a dead server costs one timeout per window.
    class Pool
      FAILURE_TTL = 30

      Slot = Struct.new(:fingerprint, :lock, :client, :tools, :failure, :retry_at)

      def initialize
        @entries = {}
        @mutex = Mutex.new
      end

      def client(connection)
        slot = entry(connection)
        slot.lock.synchronize { slot.client ||= attempt(slot) { connection.build_client } }
      end

      def tools(connection)
        slot = entry(connection)
        slot.lock.synchronize do
          slot.tools ||= attempt(slot) do
            slot.client ||= connection.build_client
            connection.discover_tools(slot.client)
          end
        end
      end

      # Removes the connection's entry and closes its client. Given a client, only while the entry
      # still holds it, so a caller with a stale client never closes the one that replaced it.
      def drop(name, client = nil)
        slot = @mutex.synchronize do
          current = @entries[name.to_s]
          @entries.delete(name.to_s) if current && (client.nil? || current.client.equal?(client))
        end
        close(slot)
      end

      def reset!
        slots = @mutex.synchronize { @entries.values.tap { @entries.clear } }
        slots.each { |slot| close(slot) }
      end

      private

      # A changed declaration (dev reload) invalidates the entry. The pool-wide lock covers only
      # this lookup.
      def entry(connection)
        stale = nil
        slot = @mutex.synchronize do
          current = @entries[connection.name]
          next current if current && current.fingerprint == connection.fingerprint

          stale = current
          @entries[connection.name] = Slot.new(connection.fingerprint, Mutex.new)
        end
        close(stale)
        slot
      end

      # Runs a connect or a discovery under the slot's lock. A failure closes the slot's client
      # and is raised again, without trying, until its window ends.
      def attempt(slot)
        raise slot.failure if slot.failure && Time.now < slot.retry_at

        begin
          yield.tap { slot.failure = nil }
        rescue StandardError => e
          close(slot)
          slot.client = nil
          slot.failure = e
          slot.retry_at = Time.now + FAILURE_TTL
          raise
        end
      end

      def close(slot)
        slot&.client&.transport&.close
      rescue StandardError
        nil # a dropped client is already gone as far as the runtime cares
      end
    end

    class << self
      def pool
        @pool ||= Pool.new
      end

      def framework_tools
        [ ConnectionSearch, ConnectionCall ]
      end

      # The connection owning a qualified name, with the bare tool name — longest connection
      # name wins, so names containing double underscores stay unambiguous.
      def resolve(definition, qualified_name)
        qualified = qualified_name.to_s
        connection = definition.connections.values
                               .select { |c| qualified.start_with?("#{c.name}#{Connection::SEPARATOR}") }
                               .max_by { |c| c.name.length }
        return nil unless connection

        [ connection, qualified.delete_prefix("#{connection.name}#{Connection::SEPARATOR}") ]
      end

      # Ranked matches for a query across every connection's discovered tools; connections that
      # cannot be reached are reported, not raised. Returns [hits, unavailable].
      def search(definition, query)
        tokens = query.to_s.downcase.scan(/[a-z0-9_]+/)
        hits = []
        unavailable = []

        definition.connections.each_value do |connection|
          begin
            candidates = connection.tools
          rescue StandardError => e
            unavailable << { connection: connection.name, error: "#{e.class.name}: #{e.message}" }
            next
          end

          candidates.each do |tool|
            haystack = "#{tool.qualified_name} #{tool.description} #{connection.description}".downcase
            score = tokens.empty? ? 1 : tokens.count { |token| haystack.include?(token) }
            hits << [ score, tool ] if score.positive?
          end
        end

        [ hits.sort_by { |score, tool| [ -score, tool.qualified_name ] }.first(25).map(&:last), unavailable ]
      end
    end

    # The model's index into every declared connection. Search hits carry each tool's qualified
    # name, description, and parameter schema — everything connection_call needs. Remote servers
    # write all three, so each is held to a size: a description past DESCRIPTION_BYTES is cut, a
    # schema past SCHEMA_BYTES is left out with a note, and the lowest-ranked hits drop out once
    # the result would pass config.max_tool_result_bytes.
    class ConnectionSearch < Xeno::Tool
      DESCRIPTION_BYTES = 2 * 1024
      SCHEMA_BYTES = 16 * 1024

      def self.tool_name = "connection_search"

      description "Search the tools available on this agent's connections (remote MCP servers). " \
                  "Returns matching tools with the name, description and parameters to use with connection_call."
      parameter :query, description: "What you want to do, in a few words"

      attr_accessor :definition

      def execute(query:)
        hits, unavailable = Connections.search(definition, query)
        session&.emit("connection.searched", { query: query, hits: hits.map(&:qualified_name) })

        payload = { tools: hits.map { |tool| hit(tool) } }
        payload[:unavailable] = unavailable if unavailable.any?
        if hits.empty?
          payload[:connections] = definition.connections.values.to_h { |c| [ c.name, c.description ] }
          payload[:note] = "No tools matched. Try other words, or search with an empty query to list everything."
        end
        fit(payload)
      end

      private

      def hit(tool)
        description = tool.description
        if description.bytesize > DESCRIPTION_BYTES
          description = "#{ToolResult.cut(description, DESCRIPTION_BYTES)}… [description truncated]"
        end
        schema_bytes = JSON.generate(tool.input_schema).bytesize
        if schema_bytes > SCHEMA_BYTES
          return { name: tool.qualified_name, description: description, parameters: nil,
                   note: "Parameter schema left out: #{schema_bytes} bytes, over the #{SCHEMA_BYTES}-byte limit." }
        end

        { name: tool.qualified_name, description: description, parameters: tool.input_schema }
      end

      # Drops the lowest-ranked hits until the payload fits config.max_tool_result_bytes, and says
      # how many were left out. The size is worked out once, not regenerated per dropped hit.
      def fit(payload)
        limit = Xeno.config.max_tool_result_bytes
        tools = payload[:tools]
        return payload if limit.nil? || tools.empty? || JSON.generate(payload).bytesize <= limit

        sizes = tools.map { |tool| JSON.generate(tool).bytesize }
        size = JSON.generate(payload.merge(note: left_out_note(tools.size, limit))).bytesize
        kept = tools.size
        while kept.positive? && size > limit
          kept -= 1
          size -= sizes[kept] + (kept.positive? ? 1 : 0) # the hit and the comma before it
        end
        payload.merge(tools: tools.first(kept), note: left_out_note(tools.size - kept, limit))
      end

      def left_out_note(count, limit)
        "#{count} more matching tools were left out to keep this result under #{limit} bytes. " \
          "Search with narrower words to see them."
      end
    end

    # Runs one discovered tool. Failures — server down, bad arguments, a tool body raising on
    # the server — come back as error results the model can read; they never fail the turn. A
    # call that timed out or broke off raises Xeno::OutcomeUnknown, and its action ends interrupted.
    class ConnectionCall < Xeno::Tool
      def self.tool_name = "connection_call"

      description "Call a tool found with connection_search. " \
                  "Pass the qualified tool name and its arguments."
      parameter :tool, description: "Qualified tool name, e.g. linear__search_issues"
      parameter :arguments, type: :object, required: false, description: "Arguments matching the tool's parameters"

      attr_accessor :definition

      def execute(tool:, arguments: nil)
        connection, bare_name = Connections.resolve(definition, tool)
        unless connection
          return { error: "unknown tool #{tool.inspect} — use connection_search to find available tools" }
        end

        discovered = connection.find_tool(bare_name)
        unless discovered
          return { error: "#{tool.inspect} is not available on the #{connection.name} connection" }
        end

        connection.call_tool(discovered.name, arguments || {})
      rescue MCP::Client::ServerError, MCP::Client::RequestHandlerError,
             MCP::Client::InputRequiredError, MCP::CancelledError, MCP::Client::ValidationError => e
        { error: "#{tool} failed: #{e.class.name.demodulize}: #{e.message}" }
      end
    end
  end
end
