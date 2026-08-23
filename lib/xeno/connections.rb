# frozen_string_literal: true

module Xeno
  # The runtime behind MCP connections: the process-wide client pool and the two framework
  # tools the model uses — connection_search to discover remote tools, connection_call to run
  # one. Remote tools never join the toolset directly; discovery keeps the context small no
  # matter how many connections an agent declares.
  module Connections
    # Clients and discovered tool lists live per process, keyed by connection name — nothing is
    # serialized into durable state, so a resume in a fresh process reconnects on first use.
    # The lock is held through connect and discovery: first use per connection is the only
    # contended moment, and duplicate stdio children would be worse than a short wait.
    class Pool
      def initialize
        @entries = {}
        @mutex = Mutex.new
      end

      def client(connection)
        @mutex.synchronize { entry(connection)[:client] ||= connection.build_client }
      end

      def tools(connection)
        @mutex.synchronize do
          slot = entry(connection)
          slot[:client] ||= connection.build_client
          slot[:tools] ||= connection.discover_tools(slot[:client])
        end
      end

      def drop(name)
        close(@mutex.synchronize { @entries.delete(name.to_s) })
      end

      def reset!
        @mutex.synchronize do
          @entries.each_value { |slot| close(slot) }
          @entries.clear
        end
      end

      private

      # A changed declaration (dev reload) invalidates the entry.
      def entry(connection)
        slot = @entries[connection.name]
        return slot if slot && slot[:fingerprint] == connection.fingerprint

        close(@entries[connection.name])
        @entries[connection.name] = { fingerprint: connection.fingerprint }
      end

      def close(slot)
        slot&.dig(:client)&.transport&.close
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
    # name, description, and parameter schema — everything connection_call needs.
    class ConnectionSearch < Xeno::Tool
      def self.tool_name = "connection_search"

      description "Search the tools available on this agent's connections (remote MCP servers). " \
                  "Returns matching tools with the name, description and parameters to use with connection_call."
      parameter :query, description: "What you want to do, in a few words"

      attr_accessor :definition

      def execute(query:)
        hits, unavailable = Connections.search(definition, query)
        session&.emit("connection.searched", { query: query, hits: hits.map(&:qualified_name) })

        payload = { tools: hits.map { |tool|
          { name: tool.qualified_name, description: tool.description, parameters: tool.input_schema }
        } }
        payload[:unavailable] = unavailable if unavailable.any?
        if hits.empty?
          payload[:connections] = definition.connections.values.to_h { |c| [ c.name, c.description ] }
          payload[:note] = "No tools matched. Try other words, or search with an empty query to list everything."
        end
        payload
      end
    end

    # Runs one discovered tool. Failures — server down, bad arguments, a tool body raising on
    # the server — come back as error results the model can read; they never fail the turn.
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
