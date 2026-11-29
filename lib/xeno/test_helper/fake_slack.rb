# frozen_string_literal: true

begin
  require "webrick"
rescue LoadError
  raise LoadError, "Xeno::FakeSlack needs webrick: add `gem \"webrick\"` to your Gemfile's test group"
end
require "json"
require "openssl"
require "socket"
require "cgi"

module Xeno
  # A fake Slack Web API for testing a Slack channel offline. It runs in a thread inside the test
  # process on an ephemeral port, like Xeno::FakeLLM, records the calls the channel makes and
  # answers ok. Point the channel at it with +api_base+, and sign the events and button clicks you
  # send in with +signed_event+ and +signed_interaction+:
  #
  #   fake = Xeno::FakeSlack.new.start
  #   channel = Xeno.channel(:slack) do
  #     signing_secret "test-secret"
  #     bot_token "xoxb-test"
  #   end
  #   channel.api_base(fake.url)
  #
  #   request = Xeno::FakeSlack.signed_event(event_payload, secret: "test-secret")
  #   post "/agent/v1/channels/slack/events", **request   # in an integration test
  #   fake.posts   # what the agent posted: "channel", "thread_ts", "text", "blocks"
  #
  # +posts+ records chat.postMessage calls, +updates+ chat.update calls, +interaction_responses+ the
  # replies to a button click's response_url (use "#{fake.url}/response_url" as the payload's
  # response_url), and +file_downloads+ the Authorization header of each download of
  # "#{fake.url}/files/pixel.png". Set +update_responses+ to script rate limits, for example
  # <tt>[ :rate_limited ]</tt> makes the next chat.update answer 429. Call +stop+ in teardown.
  class FakeSlack
    SIGNATURE_VERSION = "v0"

    # The request body and headers of a signed Events API webhook, ready to post as JSON. Pass
    # the result to an integration test's +post+ as <tt>**request</tt>.
    def self.signed_event(payload, secret:, timestamp: Time.now.to_i)
      body = JSON.generate(payload)
      { params: body, headers: signed_headers(body, secret, timestamp, "application/json") }
    end

    # The same for an interactivity payload (a button click), which Slack sends form-encoded.
    def self.signed_interaction(payload, secret:, timestamp: Time.now.to_i)
      body = "payload=#{CGI.escape(JSON.generate(payload))}"
      { params: body, headers: signed_headers(body, secret, timestamp, "application/x-www-form-urlencoded") }
    end

    def self.signed_headers(body, secret, timestamp, content_type) # :nodoc:
      digest = OpenSSL::HMAC.hexdigest("sha256", secret, "#{SIGNATURE_VERSION}:#{timestamp}:#{body}")
      {
        "Content-Type" => content_type,
        "X-Slack-Request-Timestamp" => timestamp.to_s,
        "X-Slack-Signature" => "#{SIGNATURE_VERSION}=#{digest}"
      }
    end

    attr_reader :posts, :updates, :interaction_responses, :file_downloads
    attr_accessor :update_responses

    def initialize(port: 0)
      @posts = []
      @updates = []
      @interaction_responses = []
      @file_downloads = []
      @update_responses = []
      @ts_counter = 0
      @mutex = Mutex.new
      @server = WEBrick::HTTPServer.new(
        Port: port,
        BindAddress: "127.0.0.1",
        AccessLog: [],
        Logger: WEBrick::Log.new(File::NULL)
      )
      @server.mount_proc "/chat.postMessage" do |req, res|
        ts = @mutex.synchronize { "9999.#{format('%04d', @ts_counter += 1)}" }
        @posts << JSON.parse(req.body).merge("authorization" => req["Authorization"], "ts" => ts)
        res["Content-Type"] = "application/json"
        res.body = JSON.generate({ ok: true, ts: ts })
      end
      # Serves file bytes for inbound-attachment tests (Slack's url_private_download stand-in);
      # records the Authorization header so tests can prove the bot token was sent.
      @server.mount_proc "/files/pixel.png" do |req, res|
        @file_downloads << req["Authorization"]
        res["Content-Type"] = "image/png"
        res.body = "\x89PNG-fake-bytes".b
      end
      # The stand-in for an interaction's response_url (card replacement).
      @server.mount_proc "/response_url" do |req, res|
        @interaction_responses << JSON.parse(req.body)
        res["Content-Type"] = "application/json"
        res.body = JSON.generate({ ok: true })
      end
      @server.mount_proc "/chat.update" do |req, res|
        @updates << JSON.parse(req.body).merge("authorization" => req["Authorization"])
        scripted = @mutex.synchronize { @update_responses.shift }
        res["Content-Type"] = "application/json"
        if scripted == :rate_limited
          res.status = 429
          res["Retry-After"] = "1"
          res.body = JSON.generate({ ok: false, error: "ratelimited" })
        else
          res.body = JSON.generate({ ok: true, ts: JSON.parse(req.body)["ts"] })
        end
      end
    end

    def start
      @thread = Thread.new { @server.start }
      @thread.abort_on_exception = true
      50.times do
        TCPSocket.new("127.0.0.1", port).close
        break
      rescue Errno::ECONNREFUSED, Errno::ECONNRESET
        sleep 0.05
      end
      self
    end

    def stop
      @server.shutdown
      @thread&.join(5)
    end

    def port = @server.config[:Port]
    def url = "http://127.0.0.1:#{port}"
  end
end
