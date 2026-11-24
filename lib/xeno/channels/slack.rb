# frozen_string_literal: true

require "openssl"
require "net/http"

module Xeno
  module Channels
    # The Slack channel: Events API webhook with constant-time signature verification, thread-scoped
    # sessions (continuation token = "slack:<channel>:<thread_ts>"), and approvals in the thread —
    # Block Kit cards with Approve/Deny buttons, with the plain-text protocol (reply "approve" or
    # "deny") as the always-available fallback. Interactivity posts arrive on the same endpoint as
    # events, signature-verified the same way. Mentions and DMs start sessions; thread replies
    # continue them. Post-then-edit streaming is opt-in (stream_replies).
    class Slack
      SIGNATURE_VERSION = "v0".freeze
      TIMESTAMP_TOLERANCE = 300 # seconds; replayed webhooks are rejected

      APPROVE_WORDS = %w[approve approved yes y ok 👍].freeze
      DENY_WORDS = %w[deny denied no n reject rejected 👎].freeze

      APPROVE_ACTION_ID = "xeno_approve".freeze
      DENY_ACTION_ID = "xeno_deny".freeze
      ANSWER_ACTION_ID = "xeno_answer".freeze

      def initialize(&block)
        @api_base = "https://slack.com/api"
        instance_eval(&block) if block
      end

      # --- the config DSL (setter-and-reader hybrids, like AgentConfig) ---

      def signing_secret(value = nil)
        @signing_secret = value if value
        @signing_secret
      end

      def bot_token(value = nil)
        @bot_token = value if value
        @bot_token
      end

      # Overridable for offline tests (the fake Slack API).
      def api_base(value = nil)
        @api_base = value if value
        @api_base
      end

      # Opt-in post-then-edit streaming: the reply posts on the first model delta and is edited (~1s
      # cadence, rate-limit aware) until the final text lands. Off by default — replies post once at
      # completion.
      def stream_replies(value = nil)
        @stream_replies = value unless value.nil?
        @stream_replies
      end

      # Opt-in thread continuity: replies in a thread the agent already owns continue the session
      # without mentioning the bot again. Needs the message.channels (and message.groups for
      # private channels) event subscriptions plus the matching history scopes. Off by default.
      # Replies that mention anyone are left to the mention flow, and a thread without a session
      # never starts one.
      def thread_replies(value = nil)
        @thread_replies = value unless value.nil?
        @thread_replies
      end

      # --- inbound: webhook verification + event handling ---

      def verify_signature(timestamp, signature, raw_body)
        return false if signing_secret.blank? || timestamp.blank? || signature.blank?
        return false if (Time.now.to_i - timestamp.to_i).abs > TIMESTAMP_TOLERANCE

        base = "#{SIGNATURE_VERSION}:#{timestamp}:#{raw_body}"
        digest = OpenSSL::HMAC.hexdigest("sha256", signing_secret, base)
        expected = "#{SIGNATURE_VERSION}=#{digest}"
        ActiveSupport::SecurityUtils.secure_compare(expected, signature.to_s)
      end

      def handle_event(payload)
        return handle_interaction(payload) if payload["type"] == "block_actions"

        event = payload["event"] || {}
        return if event["bot_id"].present? # never talk to ourselves

        case event["type"]
        when "app_mention"
          handle_message(event)
        when "message"
          # Edits/joins/etc. carry a subtype and are ignored.
          if event["channel_type"] == "im" && event["subtype"].blank?
            handle_message(event)
          elsif thread_replies && event["subtype"].blank? && event["thread_ts"].present?
            handle_thread_reply(event)
          end
        end
      end

      # --- outbound: delivery ---

      def deliver_completion(session, content)
        channel_id, thread_ts = thread_for(session)
        return unless channel_id

        post_message(channel: channel_id, thread_ts: thread_ts, text: content.to_s)
      end

      # One per content-bearing model reply when stream_replies is on: the runner pushes deltas, we
      # post-then-edit in the thread.
      def streamer_for(session)
        return nil unless stream_replies

        channel_id, thread_ts = thread_for(session)
        return nil unless channel_id

        Streamer.new(self, channel: channel_id, thread_ts: thread_ts)
      end

      # Approvals render as Block Kit cards (label, preview, Approve/Deny buttons) and questions
      # with choices as option buttons; the plain-text prompt rides along as the notification
      # fallback and keeps the text protocol working. Free-form questions stay text-only.
      def deliver_input_request(session, actions)
        channel_id, thread_ts = thread_for(session)
        return unless channel_id

        prompts = actions.map do |action|
          if action.kind == "question"
            question = action.input&.dig("question")
            choices = Array(action.input&.dig("choices"))
            choices.any? ? "❓ #{question} (#{choices.join(' / ')})" : "❓ #{question}"
          else
            prompt = "⏸ Approval needed: #{code_span("#{action.tool_name}(#{action.input.to_json})")} — reply *approve* or *deny*."
            [ prompt, ToolCard.for(action.tool_name, action.input).scope ].compact.join(" ")
          end
        end
        blocks = actions.flat_map do |action|
          action.kind == "question" ? question_blocks(action) : approval_blocks(action)
        end
        post_message(channel: channel_id, thread_ts: thread_ts,
                     text: prompts.join("\n"), blocks: blocks.presence)
      end

      # One approval card: the ToolCard label, its preview when there is one, and the buttons. The
      # label and preview carry text a tool, a remote server or the model wrote, so they render as
      # plain_text: nothing in them can format the card. The button value is the action id — the
      # interaction handler resolves it like any other input.
      def approval_blocks(action)
        card = ToolCard.for(action.tool_name, action.input)
        blocks = [ {
          type: "section",
          text: { type: "plain_text", text: "⏸ Approval needed\n#{card.label}", emoji: false }
        } ]
        if card.preview
          blocks << { type: "section", text: { type: "plain_text", text: card.preview[0, 2900], emoji: false } }
        end
        if card.scope
          blocks << { type: "context", elements: [ { type: "plain_text", text: card.scope, emoji: false } ] }
        end
        blocks << {
          type: "actions",
          block_id: "xeno_input_#{action.id}",
          elements: [
            { type: "button", style: "primary", action_id: APPROVE_ACTION_ID,
              value: action.id.to_s, text: { type: "plain_text", text: "Approve" } },
            { type: "button", style: "danger", action_id: DENY_ACTION_ID,
              value: action.id.to_s, text: { type: "plain_text", text: "Deny" } }
          ]
        }
        blocks
      end

      # One question card: the question with a button per choice (value carries "action|index" —
      # the recorded answer is the choice text, same as the text protocol resolves). Free-form
      # questions render no blocks; any thread reply answers them.
      def question_blocks(action)
        choices = Array(action.input&.dig("choices")).map(&:to_s).first(10)
        return [] if choices.empty?

        [
          { type: "section",
            text: { type: "mrkdwn", text: "❓ #{escape_mrkdwn(action.input&.dig('question'))}" } },
          { type: "actions",
            block_id: "xeno_input_#{action.id}",
            elements: choices.each_with_index.map do |choice, index|
              { type: "button", action_id: "#{ANSWER_ACTION_ID}_#{index}",
                value: "#{action.id}|#{index}",
                text: { type: "plain_text", text: choice[0, 75] } }
            end }
        ]
      end

      # Raised by api_post on HTTP 429; carries Slack's Retry-After.
      class RateLimited < Xeno::Error
        attr_reader :retry_after

        def initialize(retry_after:)
          @retry_after = [ retry_after.to_f, 1.0 ].max
          super("slack rate limited (retry after #{@retry_after}s)")
        end
      end

      # Post-then-edit delivery for one streaming reply: the first content delta posts the thread
      # message, later deltas edit it at most once per EDIT_INTERVAL, finish writes the final text.
      # Rate limits defer the next edit; a hard failure turns streaming off for this reply and the
      # completion post is the fallback.
      class Streamer
        EDIT_INTERVAL = 1.0 # seconds — comfortably under chat.update's tier

        def initialize(slack, channel:, thread_ts:)
          @slack = slack
          @channel = channel
          @thread_ts = thread_ts
          @buffer = +""
          @ts = nil
          @posted_text = nil
          @next_edit_at = 0.0
          @dead = false
        end

        def push(chunk)
          content = chunk.respond_to?(:content) ? chunk.content : nil
          return if @dead || content.to_s.empty?

          @buffer << content
          @ts.nil? ? start_message : edit_message(@buffer.dup)
        end

        # Returns true when this streamer delivered the reply (the runner then skips the completion
        # post); false hands delivery back.
        def finish(final_text)
          return false if @ts.nil?

          text = final_text.to_s
          return true if @posted_text == text

          wait = @next_edit_at - now
          sleep([ wait, 3.0 ].min) if wait.positive? # respect a pending rate-limit window
          @slack.api_post("chat.update", channel: @channel, ts: @ts, text: text)
          @posted_text = text
          true
        rescue StandardError => e
          Rails.logger.warn("xeno: slack streaming final edit failed: #{e.class}: #{e.message}")
          false
        end

        private

        def start_message
          payload = @slack.api_post("chat.postMessage",
                                    channel: @channel, thread_ts: @thread_ts, text: @buffer.dup)
          @ts = payload["ts"]
          @posted_text = @buffer.dup
          @next_edit_at = now + EDIT_INTERVAL
        rescue StandardError => e
          @dead = true
          Rails.logger.warn("xeno: slack streaming post failed: #{e.class}: #{e.message}")
        end

        def edit_message(text)
          return if now < @next_edit_at

          @slack.api_post("chat.update", channel: @channel, ts: @ts, text: text)
          @posted_text = text
          @next_edit_at = now + EDIT_INTERVAL
        rescue RateLimited => e
          @next_edit_at = now + e.retry_after
        rescue StandardError => e
          @dead = true
          Rails.logger.warn("xeno: slack streaming edit failed: #{e.class}: #{e.message}")
        end

        def now
          Process.clock_gettime(Process::CLOCK_MONOTONIC)
        end
      end

      # One JSON POST to the Slack Web API; 429 becomes RateLimited (with Retry-After), any other
      # failure raises Xeno::Error.
      def api_post(method, payload)
        uri = URI("#{api_base}/#{method}")
        request = Net::HTTP::Post.new(uri)
        request["Authorization"] = "Bearer #{bot_token}"
        request["Content-Type"] = "application/json; charset=utf-8"
        request.body = JSON.generate(payload)

        response = Net::HTTP.start(uri.host, uri.port, use_ssl: uri.scheme == "https", read_timeout: 10) do |http|
          http.request(request)
        end
        parsed = JSON.parse(response.body) rescue {}

        raise RateLimited.new(retry_after: response["Retry-After"]) if response.code.to_i == 429
        unless response.is_a?(Net::HTTPSuccess) && parsed["ok"]
          raise Xeno::Error, "slack #{method} failed: #{response.code} #{parsed['error']}"
        end

        parsed
      end

      private

      # One button click from a block_actions payload (already signature-verified). The click
      # resolves the action exactly once — the claim makes buttons and the text protocol mutually
      # exclusive — and the card is updated in place through the payload's response_url.
      def handle_interaction(payload)
        click = Array(payload["actions"]).first
        return unless click

        decision =
          case click["action_id"]
          when APPROVE_ACTION_ID then "approved"
          when DENY_ACTION_ID then "denied"
          when /\A#{ANSWER_ACTION_ID}_\d+\z/ then "answered"
          end
        return unless decision

        action_id, choice_index = click["value"].to_s.split("|", 2)
        action = Action.find_by(id: action_id.to_i)
        return unless action && action.turn.session.channel == "slack"

        answer = Array(action.input&.dig("choices"))[choice_index.to_i].to_s if decision == "answered"
        return if decision == "answered" && answer.blank?

        principal = {
          "type" => "slack",
          "user_id" => payload.dig("user", "id"),
          "team_id" => payload.dig("user", "team_id")
        }
        outcome = resolve_input(action, decision, principal, answer: answer)
        case outcome
        when :refused
          respond_to_interaction(payload["response_url"], "Only the person who asked can answer this.",
                                 replace_original: false)
        when :closed
          respond_to_interaction(payload["response_url"], "This session was closed.")
        else
          respond_to_interaction(payload["response_url"],
                                 interaction_outcome(action, decision, answer, principal, outcome == :resolved))
        end
      end

      def interaction_outcome(action, decision, answer, principal, resolved)
        return "This request was already handled." unless resolved

        by = "<@#{principal['user_id']}>"
        case decision
        when "answered" then "💬 #{escape_mrkdwn(answer)} — answered by #{by}"
        when "approved" then "✅ Approved by #{by}: #{code_span(ToolCard.for(action.tool_name, action.input).label)}"
        else "⛔️ Denied by #{by}: #{code_span(ToolCard.for(action.tool_name, action.input).label)}"
        end
      end

      # Exactly-once resolution: the dedup claim and the resolution commit together, so a double
      # click, a race with the text protocol, or a crash between the two never double-resolves.
      # Returns :resolved, :refused (not the requester; nothing claimed), :closed (the session
      # ended), or :handled when someone else already won.
      def resolve_input(action, decision, principal, answer: nil)
        outcome = :handled
        Dedup.transaction do
          if Dedup.claim("slack_input", action.id.to_s)
            case decision
            when "approved" then Inputs.approve!(action, principal: principal)
            when "denied" then Inputs.deny!(action, principal: principal)
            else Inputs.answer!(action, answer, principal: principal)
            end
            outcome = :resolved
          end
        end
        outcome
      rescue Xeno::ResponderRefused
        :refused
      rescue Xeno::SessionClosed
        :closed
      rescue Xeno::Error
        :handled # the action was resolved through another door (dev UI, HTTP) first
      end

      # Posts to the interaction's response_url: by default the reply replaces the card; with
      # +replace_original: false+ it is an ephemeral note to the clicker. Delivery nicety: failures
      # log and move on.
      def respond_to_interaction(response_url, text, replace_original: true)
        return if response_url.blank?

        uri = URI(response_url)
        request = Net::HTTP::Post.new(uri)
        request["Content-Type"] = "application/json; charset=utf-8"
        body = { replace_original: replace_original, text: text }
        body[:response_type] = "ephemeral" unless replace_original
        request.body = JSON.generate(body)
        Net::HTTP.start(uri.host, uri.port, use_ssl: uri.scheme == "https", read_timeout: 10) do |http|
          http.request(request)
        end
      rescue StandardError => e
        Rails.logger.warn("xeno: slack response_url post failed: #{e.class}: #{e.message}")
      end

      def escape_mrkdwn(text)
        text.to_s.gsub("&", "&amp;").gsub("<", "&lt;").gsub(">", "&gt;")
      end

      # Text inside a code span is never formatted, so only a backtick could close the span
      # early; it becomes a lookalike.
      def code_span(text)
        "`#{escape_mrkdwn(text).tr('`', 'ˋ')}`"
      end

      def handle_message(event)
        text = strip_mention(event["text"].to_s).strip
        blobs = store_files(event["files"])
        return if text.empty? && blobs.empty?

        content = Attachments.payload(text, blobs)
        token = "slack:#{event['channel']}:#{event['thread_ts'] || event['ts']}"

        session = Session.find_by(continuation_token: token)
        if session&.active?
          continue_session(session, content, principal_for(event))
        else
          Session.start!(message: content, channel: "slack",
                         principal: principal_for(event), continuation_token: token)
        end
      end

      # An unmentioned reply in a thread the agent owns (thread_replies opt-in). A reply that
      # mentions anyone stays with the mention flow — the same message also arrives as an
      # app_mention when the bot is the one mentioned, and processing both would double-handle it.
      # A thread without a session never starts one.
      def handle_thread_reply(event)
        return if event["text"].to_s.match?(/<@[A-Z0-9]+>/)

        session = Session.find_by(continuation_token: "slack:#{event['channel']}:#{event['thread_ts']}")
        return unless session&.active?

        text = event["text"].to_s.strip
        blobs = store_files(event["files"])
        return if text.empty? && blobs.empty?

        continue_session(session, Attachments.payload(text, blobs), principal_for(event))
      end

      def principal_for(event)
        {
          "type" => "slack",
          "user_id" => event["user"],
          "team_id" => event["team"],
          "channel_id" => event["channel"]
        }
      end

      # Shared files become attachments (files:read scope). Caps are checked against Slack's
      # metadata before the download, while the bytes stream in, and against the stored bytes; a
      # file over the caps, past the per-message count, or hosted off Slack is skipped with a
      # warning, never a dropped message.
      def store_files(files)
        files = Array(files)
        limit = Xeno.config.max_attachments_per_message
        if limit && files.size > limit
          Rails.logger.warn("xeno: slack message carries #{files.size} files; keeping the first #{limit}")
          files = files.first(limit)
        end

        files.filter_map do |file|
          Rails.logger.warn("xeno: slack file #{file['name']} has no size; checking it while downloading") if file["size"].nil?
          Attachments.validate!(filename: file["name"], content_type: file["mimetype"],
                                byte_size: file["size"])
          bytes = download_file(file["url_private_download"] || file["url_private"])
          next nil unless bytes

          Attachments.store!(io: StringIO.new(bytes), filename: file["name"],
                             content_type: file["mimetype"], byte_size: bytes.bytesize)
        rescue Xeno::Error => e
          Rails.logger.warn("xeno: slack file #{file['name']} skipped: #{e.message}")
          nil
        end
      end

      # Streams one file with the bot token, aborting once it passes max_attachment_bytes, so a
      # missing or understated size never buffers more than the cap. The token only goes to
      # Slack's own hosts (or the api_base host an offline setup points at).
      def download_file(url)
        return nil if url.blank?

        uri = URI(url)
        unless slack_file_host?(uri)
          Rails.logger.warn("xeno: slack file on #{uri.host.inspect} is not on a Slack host — skipped")
          return nil
        end

        request = Net::HTTP::Get.new(uri)
        request["Authorization"] = "Bearer #{bot_token}"
        limit = Xeno.config.max_attachment_bytes
        Net::HTTP.start(uri.host, uri.port, use_ssl: uri.scheme == "https", read_timeout: 30) do |http|
          http.request(request) do |response|
            unless response.is_a?(Net::HTTPSuccess)
              Rails.logger.warn("xeno: slack file download failed: #{response.code}")
              return nil
            end

            body = "".b
            response.read_body do |chunk|
              body << chunk
              raise Xeno::Error, "larger than #{limit} bytes" if limit && body.bytesize > limit
            end
            return body
          end
        end
      end

      def slack_file_host?(uri)
        host = uri.host.to_s.downcase
        return true if host == URI(api_base).host

        uri.scheme == "https" && (host == "slack.com" || host.end_with?(".slack.com"))
      end

      # A reply into a waiting thread resolves the first pending input;
      # an unrelated reply is held as the next message — never an
      # auto-deny, never a forced answer.
      # - approvals: approve/deny words resolve when the sender may answer
      #   (see Xeno::Inputs); anything else holds.
      # - questions with choices: match by 1-based index, label, or exact
      #   option text; no match holds.
      # - free-form questions: any text is the answer.
      # - a reply carrying files always holds, files included.
      def continue_session(session, content, principal)
        text = Attachments.text_of(content)
        pending = Action.joins(:turn)
                        .where(xeno_turns: { session_id: session.id }, status: "pending_approval")
                        .order(:id)
                        .first

        if pending && session.status == "waiting" && Attachments.blob_ids_of(content).empty?
          if pending.kind == "question"
            answer = match_answer(pending, text)
            if answer
              resolve_input(pending, "answered", principal, answer: answer)
            else
              session.receive_message!(content, principal: principal) # held; the question stays pending
            end
          elsif (decision = text_decision(text))
            refused = resolve_input(pending, decision, principal) == :refused
            session.receive_message!(content, principal: principal) if refused # held; the approval stays pending
          else
            session.receive_message!(content, principal: principal) # held; the approval stays pending
          end
        else
          session.receive_message!(content, principal: principal)
        end
      end

      def text_decision(text)
        if APPROVE_WORDS.include?(text.downcase)
          "approved"
        elsif DENY_WORDS.include?(text.downcase)
          "denied"
        end
      end

      # The resolved answer for a question, or nil to hold the reply.
      def match_answer(action, text)
        choices = Array(action.input&.dig("choices")).map(&:to_s)
        return text if choices.empty? # free-form: any text answers

        normalized = text.strip
        if normalized.match?(/\A\d+\z/)
          index = normalized.to_i
          return choices[index - 1] if index.between?(1, choices.size)
        end

        choices.find { |choice| choice.casecmp?(normalized) }
      end

      def strip_mention(text)
        text.gsub(/<@[A-Z0-9]+>/, " ")
      end

      def thread_for(session)
        token = session.continuation_token ||
                session.metadata&.dig("released_continuation_token")
        return nil unless token&.start_with?("slack:")

        _prefix, channel_id, thread_ts = token.split(":", 3)
        [ channel_id, thread_ts ]
      end

      def post_message(channel:, thread_ts:, text:, blocks: nil)
        payload = { channel: channel, thread_ts: thread_ts, text: text }
        payload[:blocks] = blocks if blocks
        api_post("chat.postMessage", payload)
      end
    end
  end
end
