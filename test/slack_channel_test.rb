# frozen_string_literal: true

require "test_helper"

# The Slack channel, fully offline: signed Events API webhooks in, a fake
# Slack Web API recording chat.postMessage out.
class SlackChannelTest < ActionDispatch::IntegrationTest
  include ActiveJob::TestHelper

  SECRET = "test-signing-secret".freeze

  setup do
    # Load the app definition FIRST (it registers the dummy's channel
    # fixture); our test channel then replaces it for the whole test.
    Xeno.definition

    @fake_slack = FakeSlack.new.start
    @channel = Xeno.channel(:slack) do
      signing_secret SECRET
      bot_token "xoxb-test-token"
    end
    @channel.api_base(@fake_slack.url)
  end

  teardown do
    @fake_slack.stop
    Xeno::Channels.registry.delete(:slack)
  end

  def signed_post(payload, timestamp: Time.now.to_i, secret: SECRET)
    post "/agent/v1/channels/slack/events",
      **Xeno::FakeSlack.signed_event(payload, secret: secret, timestamp: timestamp)
  end

  def signed_interaction(payload, timestamp: Time.now.to_i, secret: SECRET)
    post "/agent/v1/channels/slack/events",
      **Xeno::FakeSlack.signed_interaction(payload, secret: secret, timestamp: timestamp)
  end

  # Clicks come from the session's starter (U7, team T1) unless a test says otherwise.
  def block_action_payload(action, action_id:, user: "U7", team: "T1")
    {
      type: "block_actions",
      user: { id: user, team_id: team },
      response_url: "#{@fake_slack.url}/response_url",
      actions: [ {
        action_id: action_id, block_id: "xeno_input_#{action.id}",
        value: action.id.to_s, action_ts: "99.1"
      } ]
    }
  end

  def park_on_charge(channel:, ts:)
    start_fake_llm do |body|
      if FakeLLM.tool_result_in_current_turn?(body)
        FakeLLM.text("settled")
      else
        FakeLLM.tool_call("charge_card", { amount_cents: 4200 }, id: "call_bk_#{channel}")
      end
    end
    perform_enqueued_jobs do
      signed_post(mention_event("charge me", channel: channel, ts: ts))
    end
    session = Xeno::Session.order(:id).last
    [ session, session.turns.sole.actions.sole ]
  end

  def mention_event(text, channel: "C42", ts: "1000.1", thread_ts: nil, user: "U7")
    {
      type: "event_callback",
      event: {
        type: "app_mention", text: text, channel: channel,
        ts: ts, thread_ts: thread_ts, user: user, team: "T1"
      }.compact
    }
  end

  test "the fake ships with the public test helper and signs events the endpoint accepts" do
    assert_same Xeno::FakeSlack, FakeSlack
    request = Xeno::FakeSlack.signed_event({ type: "url_verification", challenge: "pub-1" }, secret: SECRET)
    post "/agent/v1/channels/slack/events", **request
    assert_equal "pub-1", JSON.parse(response.body)["challenge"]

    forged = Xeno::FakeSlack.signed_event({ type: "url_verification", challenge: "x" }, secret: "other")
    post "/agent/v1/channels/slack/events", **forged
    assert_response :unauthorized
  end

  test "url_verification handshake echoes the challenge" do
    signed_post({ type: "url_verification", challenge: "chal-123" })
    assert_response :success
    assert_equal "chal-123", JSON.parse(response.body)["challenge"]
  end

  test "the endpoint loads the agent's channels itself, so a fresh process answers Slack" do
    Xeno.reset_definition!
    Xeno::Channels.registry.clear

    signed_post({ type: "url_verification", challenge: "chal-fresh" },
                secret: ENV.fetch("SLACK_SIGNING_SECRET", "dummy-signing-secret"))
    assert_response :success
    assert_equal "chal-fresh", JSON.parse(response.body)["challenge"]
  end

  test "the event job loads the agent's channels itself, so a fresh worker handles the event" do
    start_fake_llm { Xeno::FakeLLM.text("hi") }
    previous_api_base = ENV["FAKE_SLACK_URL"]
    ENV["FAKE_SLACK_URL"] = @fake_slack.url # where the dummy's channel file posts once it loads
    Xeno.reset_definition!
    Xeno::Channels.registry.clear

    Xeno::SlackEventJob.perform_now(mention_event("<@UBOT> hello from a fresh worker", ts: "7000.1").as_json)

    session = Xeno::Session.find_by(continuation_token: "slack:C42:7000.1")
    assert session, "expected the mention to start a session"
    assert_equal "slack", session.channel
  ensure
    ENV["FAKE_SLACK_URL"] = previous_api_base
  end

  test "signature verification fails closed" do
    # Wrong secret.
    signed_post(mention_event("hi"), secret: "wrong-secret")
    assert_response :unauthorized

    # Stale timestamp (replay).
    signed_post(mention_event("hi"), timestamp: 10.minutes.ago.to_i)
    assert_response :unauthorized

    # No channel configured at all.
    Xeno::Channels.registry.delete(:slack)
    signed_post(mention_event("hi"))
    assert_response :not_found
  end

  test "a mention starts a thread-scoped session and the answer posts back" do
    start_fake_llm { |_body| FakeLLM.text("hello from the agent") }

    perform_enqueued_jobs do
      signed_post(mention_event("<@BOT1> what's up?", channel: "C42", ts: "1000.1"))
    end
    assert_response :success

    session = Xeno::Session.order(:id).last
    assert_equal "slack", session.channel
    assert_equal "slack:C42:1000.1", session.continuation_token
    assert_equal "U7", session.principal["user_id"]
    assert_equal "what's up?", session.turns.sole.user_message["contents"].first.strip

    post_payload = @fake_slack.posts.sole
    assert_equal "C42", post_payload["channel"]
    assert_equal "1000.1", post_payload["thread_ts"]
    assert_equal "hello from the agent", post_payload["text"]
    assert_equal "Bearer xoxb-test-token", post_payload["authorization"]
  end

  test "a thread reply continues the same session" do
    start_fake_llm { |body| FakeLLM.text("answer #{body['messages'].count { |m| m['role'] == 'user' }}") }

    perform_enqueued_jobs do
      signed_post(mention_event("first", channel: "C9", ts: "2000.1"))
    end
    session = Xeno::Session.order(:id).last

    perform_enqueued_jobs do
      signed_post(mention_event("second", channel: "C9", ts: "2000.5", thread_ts: "2000.1"))
    end

    assert_equal session.id, Xeno::Session.order(:id).last.id, "no new session for a thread reply"
    assert_equal 2, session.turns.count
    assert_equal "answer 2", @fake_slack.posts.last["text"]
  end

  test "approval over Slack: park posts a prompt, 'approve' resumes, tool runs once" do
    start_fake_llm do |body|
      if FakeLLM.tool_result_in_current_turn?(body)
        FakeLLM.text("charged, receipt sent")
      else
        FakeLLM.tool_call("charge_card", { amount_cents: 4200 }, id: "call_slack_charge")
      end
    end

    charge_log = File.join(Dir.mktmpdir, "charges.txt")
    ENV["CHARGE_LOG"] = charge_log
    begin
      perform_enqueued_jobs do
        signed_post(mention_event("charge me $42", channel: "C11", ts: "3000.1"))
      end

      session = Xeno::Session.order(:id).last
      assert_equal "waiting", session.reload.status
      refute File.exist?(charge_log)

      prompt = @fake_slack.posts.last
      assert_match(/Approval needed/, prompt["text"])
      assert_match(/charge_card/, prompt["text"])
      assert_equal "3000.1", prompt["thread_ts"]

      # The human replies "approve" in the thread.
      perform_enqueued_jobs do
        signed_post(mention_event("approve", channel: "C11", ts: "3000.9", thread_ts: "3000.1"))
      end

      assert_equal "completed", session.turns.sole.reload.status
      assert_equal [ "charged 4200" ], File.readlines(charge_log).map(&:strip)
      assert_equal "charged, receipt sent", @fake_slack.posts.last["text"]

      action = session.turns.sole.actions.sole
      assert_equal "slack", action.resolved_by["type"]
      assert_equal "U7", action.resolved_by["user_id"]
    ensure
      ENV.delete("CHARGE_LOG")
    end
  end

  test "deny over Slack" do
    start_fake_llm do |body|
      if FakeLLM.tool_result_in_current_turn?(body)
        FakeLLM.text("understood, cancelled")
      else
        FakeLLM.tool_call("charge_card", { amount_cents: 4200 }, id: "call_slack_deny")
      end
    end

    perform_enqueued_jobs do
      signed_post(mention_event("charge me", channel: "C12", ts: "4000.1"))
    end
    session = Xeno::Session.order(:id).last

    perform_enqueued_jobs do
      signed_post(mention_event("deny", channel: "C12", ts: "4000.9", thread_ts: "4000.1"))
    end

    assert_equal "denied", session.turns.sole.actions.sole.reload.status
    assert_equal "understood, cancelled", @fake_slack.posts.last["text"]
  end

  test "a question is answered by the next thread reply" do
    start_fake_llm do |body|
      if FakeLLM.tool_result_in_current_turn?(body)
        answer = JSON.parse(body["messages"].select { |m| m["role"] == "tool" }.last["content"])["answer"]
        FakeLLM.text("great, #{answer} it is")
      else
        FakeLLM.tool_call("ask_question", { question: "Which day?", choices: [ "Mon", "Tue" ] },
                          id: "call_slack_q_#{body['messages'].size}")
      end
    end

    perform_enqueued_jobs do
      signed_post(mention_event("book a meeting", channel: "C13", ts: "5000.1"))
    end
    prompt = @fake_slack.posts.last
    assert_match(/Which day\?/, prompt["text"])
    assert_match(/Mon \/ Tue/, prompt["text"])

    perform_enqueued_jobs do
      signed_post(mention_event("Tue", channel: "C13", ts: "5000.9", thread_ts: "5000.1"))
    end
    assert_equal "great, Tue it is", @fake_slack.posts.last["text"]
  end

  test "question choices resolve by index, by case-insensitive label, and someone else's unrelated reply is held" do
    start_fake_llm do |body|
      if FakeLLM.tool_result_in_current_turn?(body)
        answer = JSON.parse(body["messages"].select { |m| m["role"] == "tool" }.last["content"])["answer"]
        FakeLLM.text("booked for #{answer}")
      else
        FakeLLM.tool_call("ask_question", { question: "Which day?", choices: [ "Monday", "Tuesday" ] },
                          id: "call_hitl_#{body['messages'].size}")
      end
    end

    perform_enqueued_jobs do
      signed_post(mention_event("book it", channel: "C90", ts: "9500.1"))
    end
    session = Xeno::Session.order(:id).last
    question = Xeno::Action.joins(:turn).where(xeno_turns: { session_id: session.id }).sole

    # Someone else's unrelated reply is HELD: queued as the next message, never a forced answer.
    perform_enqueued_jobs do
      signed_post(mention_event("actually what's the weather like?", channel: "C90", ts: "9500.2", thread_ts: "9500.1",
                                                                  user: "U9"))
    end
    assert_equal "pending_approval", question.reload.status, "the question survives an unrelated reply"
    held = session.turns.order(:sequence).last
    assert_equal [ "actually what's the weather like?" ], held.user_message["contents"],
      "the unrelated reply became the next staged turn"

    # An index reply resolves to the option's label.
    perform_enqueued_jobs do
      signed_post(mention_event("2", channel: "C90", ts: "9500.3", thread_ts: "9500.1"))
    end
    assert_equal "completed", question.reload.status
    assert_equal({ "answer" => "Tuesday" }, JSON.parse(question.output["content"]))
    assert_includes @fake_slack.posts.map { |p| p["text"] }, "booked for Tuesday"
  end

  test "question labels match case-insensitively" do
    start_fake_llm do |body|
      if FakeLLM.tool_result_in_current_turn?(body)
        FakeLLM.text("noted")
      else
        FakeLLM.tool_call("ask_question", { question: "Which day?", choices: [ "Monday", "Tuesday" ] },
                          id: "call_hitl_ci_#{body['messages'].size}")
      end
    end

    perform_enqueued_jobs do
      signed_post(mention_event("book it", channel: "C91", ts: "9600.1"))
      signed_post(mention_event("tuesday", channel: "C91", ts: "9600.2", thread_ts: "9600.1"))
    end

    session = Xeno::Session.order(:id).last
    question = Xeno::Action.joins(:turn).where(xeno_turns: { session_id: session.id }).sole
    assert_equal({ "answer" => "Tuesday" }, JSON.parse(question.output["content"]),
      "the reply resolves to the canonical option label")
  end

  test "bot messages and subtyped messages are ignored" do
    start_fake_llm

    assert_no_difference "Xeno::Session.count" do
      signed_post({ type: "event_callback",
                    event: { type: "app_mention", text: "loop!", channel: "C1", ts: "1.1",
                             user: "UBOT", bot_id: "B99" } })
      assert_response :success

      signed_post({ type: "event_callback",
                    event: { type: "message", channel_type: "im", subtype: "message_changed",
                             text: "edited", channel: "D1", ts: "2.2", user: "U1" } })
      assert_response :success
    end
  end

  test "stream_replies: the reply posts on the first delta, edits to the final answer, and never double-posts" do
    @channel.stream_replies true
    fake = start_fake_llm { |_body| FakeLLM.text("one two three four five six") }
    fake.stream_delay = 0.6 # trickle the deltas so the 1s edit throttle is exercised

    perform_enqueued_jobs do
      signed_post(mention_event("stream to me", channel: "C80", ts: "9000.1").merge(event_id: "Ev0100"))
    end

    assert fake.requests.all? { |r| r["stream"] }, "the runner streamed the model call"
    assert_equal 1, @fake_slack.posts.size, "one thread message, then edits — no completion double-post"
    first_post = @fake_slack.posts.sole
    assert_equal "9000.1", first_post["thread_ts"]
    assert "one two three four five six".start_with?(first_post["text"].strip),
      "the first post carries the earliest deltas"

    assert_operator @fake_slack.updates.size, :>=, 1
    final = @fake_slack.updates.last
    assert_equal "one two three four five six", final["text"]
    assert_equal first_post["ts"], final["ts"], "edits target the posted message"

    session = Xeno::Session.order(:id).last
    assert_equal "completed", session.turns.sole.status
  ensure
    @channel.stream_replies false
  end

  test "stream_replies: a rate-limited final edit falls back to a completion post" do
    @channel.stream_replies true
    @fake_slack.update_responses = [ :rate_limited ]
    start_fake_llm { |_body| FakeLLM.text("the final answer") }

    perform_enqueued_jobs do
      signed_post(mention_event("stream me", channel: "C81", ts: "9100.1").merge(event_id: "Ev0101"))
    end

    assert_equal 1, @fake_slack.updates.size, "the edit was attempted and 429'd"
    assert_equal 2, @fake_slack.posts.size, "initial streamed post + the reliable completion fallback"
    assert_equal "the final answer", @fake_slack.posts.last["text"]
    assert_equal "completed", Xeno::Session.order(:id).last.turns.sole.status,
      "delivery trouble never touches the turn"
  ensure
    @channel.stream_replies false
    @fake_slack.update_responses = []
  end

  test "stream_replies: a cancel during the stream stops the reply and ends the turn cancelled" do
    @channel.stream_replies true
    answer = "one two three four five six"
    fake = start_fake_llm { |_body| FakeLLM.text(answer) }
    fake.stream_delay = 0.6 # RubyLLM reads the flag between deltas, at most once a second
    # The cancel lands once the first delta is in the thread, on a record of its own, as the
    # cancel endpoint's would. It is set from the runner's thread: during a request, the test's
    # one database connection is not free for the fake server's.
    cancelled = false
    @channel.define_singleton_method(:streamer_for) do |session|
      super(session).tap do |streamer|
        streamer.define_singleton_method(:push) do |chunk|
          super(chunk)
          Xeno::Session.find(session.id).chat.cancel unless cancelled
          cancelled = true
        end
      end
    end

    perform_enqueued_jobs do
      signed_post(mention_event("stream to me", channel: "C82", ts: "9200.1").merge(event_id: "Ev0102"))
    end

    session = Xeno::Session.order(:id).last
    assert_equal "cancelled", session.turns.sole.status
    assert_equal [ "cancelled" ], outcomes(session, "model.settled")
    assert_equal 1, @fake_slack.posts.size, "the streamed post, and no completion post after it"
    shown = [ @fake_slack.posts.sole["text"], *@fake_slack.updates.map { |update| update["text"] } ]
    assert answer.start_with?(shown.last.strip), "the thread shows the start of the answer"
    refute_includes shown, answer, "the reply stopped before the whole answer"
  ensure
    @channel.stream_replies false
  end

  test "a Slack retry storm produces exactly one session and one message (event_id dedup)" do
    start_fake_llm { |_body| FakeLLM.text("stormy") }

    payload = mention_event("storm test", channel: "C77", ts: "7000.1").merge(event_id: "Ev0001")
    assert_difference "Xeno::Session.count", 1 do
      perform_enqueued_jobs do
        3.times { signed_post(payload) } # Slack redelivers on missed acks
        assert_response :success
      end
    end

    session = Xeno::Session.order(:id).last
    assert_equal 1, session.turns.count, "one message, one turn — the retries died at the dedup row"
    assert_equal 1, Xeno::Dedup.where(scope: "slack_event", key: "Ev0001").count
    assert_equal 1, @fake_slack.posts.size
  end

  test "the endpoint acks fast: session work is deferred to the queue" do
    start_fake_llm { |_body| FakeLLM.text("later") }

    payload = mention_event("defer me", channel: "C78", ts: "8000.1").merge(event_id: "Ev0002")
    assert_no_difference "Xeno::Session.count" do
      assert_enqueued_with(job: Xeno::SlackEventJob) do
        signed_post(payload)
      end
      assert_response :success
    end

    # The queue catches up; the session materializes.
    assert_difference "Xeno::Session.count", 1 do
      perform_enqueued_jobs
    end
  end

  test "a DM starts a session too" do
    start_fake_llm { |_body| FakeLLM.text("dm reply") }

    perform_enqueued_jobs do
      signed_post({ type: "event_callback",
                    event: { type: "message", channel_type: "im", text: "hi there",
                             channel: "D77", ts: "6000.1", user: "U7", team: "T1" } })
    end

    session = Xeno::Session.order(:id).last
    assert_equal "slack:D77:6000.1", session.continuation_token
    assert_equal "dm reply", @fake_slack.posts.sole["text"]
  end

  def channel_message_event(text, channel:, ts:, thread_ts:, user: "U7")
    { type: "event_callback",
      event: { type: "message", channel_type: "channel", text: text, channel: channel,
               ts: ts, thread_ts: thread_ts, user: user, team: "T1" } }
  end

  test "unmentioned thread replies are ignored by default" do
    start_fake_llm { |_body| FakeLLM.text("hi") }
    perform_enqueued_jobs do
      signed_post(mention_event("<@BOT1> start", channel: "C40", ts: "9000.1"))
    end
    session = Xeno::Session.order(:id).last

    perform_enqueued_jobs do
      signed_post(channel_message_event("a bare reply", channel: "C40", ts: "9000.5", thread_ts: "9000.1"))
    end
    assert_equal 1, session.turns.count, "without the opt-in a bare reply must not continue the session"
  end

  test "thread_replies: an unmentioned reply continues the session — even resolving an approval" do
    @channel.thread_replies(true)
    _session, action = park_on_charge(channel: "C41", ts: "9100.1")

    perform_enqueued_jobs do
      signed_post(channel_message_event("approve", channel: "C41", ts: "9100.5", thread_ts: "9100.1"))
    end

    assert_equal "completed", action.reload.status
    assert_equal "U7", action.resolved_by["user_id"]
  end

  test "thread_replies: a reply mentioning someone stays with the mention flow" do
    @channel.thread_replies(true)
    start_fake_llm { |_body| FakeLLM.text("hi") }
    perform_enqueued_jobs do
      signed_post(mention_event("<@BOT1> start", channel: "C42x", ts: "9200.1"))
    end
    session = Xeno::Session.order(:id).last

    # The same mention-bearing message arrives on the message subscription too; only the
    # app_mention flow may handle it, or every mention would be processed twice.
    perform_enqueued_jobs do
      signed_post(channel_message_event("<@BOT1> and again", channel: "C42x", ts: "9200.5", thread_ts: "9200.1"))
    end
    assert_equal 1, session.turns.count
  end

  test "thread_replies: a thread without a session never starts one" do
    @channel.thread_replies(true)
    start_fake_llm { |_body| FakeLLM.text("hi") }

    assert_no_difference "Xeno::Session.count" do
      perform_enqueued_jobs do
        signed_post(channel_message_event("random chatter", channel: "C43", ts: "9300.5", thread_ts: "9300.1"))
      end
    end
  end

  test "a shared file becomes an attachment on the user message (files:read)" do
    seen_parts = nil
    start_fake_llm do |body|
      seen_parts = body["messages"].filter_map { |m| m["content"] if m["content"].is_a?(Array) }.flatten
      FakeLLM.text("nice screenshot")
    end

    event = mention_event("<@BOT1> look at this", channel: "C30", ts: "8000.1")
    event[:event][:files] = [ {
      name: "pixel.png", mimetype: "image/png", size: 15,
      url_private_download: "#{@fake_slack.url}/files/pixel.png"
    } ]
    perform_enqueued_jobs { signed_post(event) }

    session = Xeno::Session.order(:id).last
    user_row = session.chat.messages_association.where(role: "user").sole
    assert_equal "pixel.png", user_row.attachments.sole.filename.to_s
    assert_equal "Bearer xoxb-test-token", @fake_slack.file_downloads.sole,
                 "the download must carry the bot token (files:read)"
    assert(seen_parts&.any? { |part| part["type"] == "image_url" })
    assert_equal "nice screenshot", @fake_slack.posts.last["text"]
  end

  test "a shared file over the caps is skipped, the message still lands" do
    start_fake_llm { |_body| FakeLLM.text("noted, no file") }

    event = mention_event("<@BOT1> heavy file", channel: "C31", ts: "8100.1")
    event[:event][:files] = [ {
      name: "video.mov", mimetype: "video/quicktime", size: 900_000_000,
      url_private_download: "#{@fake_slack.url}/files/pixel.png"
    } ]
    perform_enqueued_jobs { signed_post(event) }

    session = Xeno::Session.order(:id).last
    user_row = session.chat.messages_association.where(role: "user").sole
    assert_equal "heavy file", user_row.content
    assert_not user_row.attachments.attached?
    assert_empty @fake_slack.file_downloads, "over-cap files are never downloaded"
  end

  test "an approval word that carries a file is never an answer: the requester's withdraws, the file rides along" do
    start_fake_llm do |body|
      if FakeLLM.tool_result?(body)
        FakeLLM.text("got your file instead")
      else
        FakeLLM.tool_call("charge_card", { amount_cents: 4200 }, id: "call_file_word")
      end
    end
    perform_enqueued_jobs { signed_post(mention_event("charge me", channel: "C32", ts: "8200.1")) }
    session = Xeno::Session.order(:id).last
    action = session.turns.sole.actions.sole
    event = mention_event("approve", channel: "C32", ts: "8200.2", thread_ts: "8200.1")
    event[:event][:files] = [ { name: "pixel.png", mimetype: "image/png", size: 15,
                                url_private_download: "#{@fake_slack.url}/files/pixel.png" } ]

    perform_enqueued_jobs { signed_post(event) }

    assert_equal "denied", action.reload.status, "a reply carrying files never approves"
    assert JSON.parse(action.output["content"])["withdrawn"]
    assert_equal 1, session.turns.count, "the same turn went on with the reply"
    user_row = session.chat.messages_association.where(role: "user").order(:id).last
    assert_equal "approve", user_row.content
    assert_equal "pixel.png", user_row.attachments.sole.filename.to_s, "the file rides along"
    assert_equal "got your file instead", @fake_slack.posts.last["text"]
  end

  test "the requester's reply that answers nothing withdraws the approval; someone else's waits" do
    @channel.thread_replies(true)
    charge_log = File.join(Dir.mktmpdir, "charges.txt")
    ENV["CHARGE_LOG"] = charge_log
    start_fake_llm do |body|
      if FakeLLM.tool_result?(body)
        FakeLLM.text("ok, not charging: #{FakeLLM.last_user_content(body)}")
      else
        FakeLLM.tool_call("charge_card", { amount_cents: 4200 }, id: "call_withdraw_reply")
      end
    end
    perform_enqueued_jobs { signed_post(mention_event("charge me", channel: "C33", ts: "8300.1")) }
    session = Xeno::Session.order(:id).last
    action = session.turns.sole.actions.sole

    perform_enqueued_jobs do
      signed_post(channel_message_event("hold on, wrong card?", channel: "C33", ts: "8300.2", thread_ts: "8300.1", user: "U9"))
    end
    assert_equal "pending_approval", action.reload.status, "another person's reply waits"

    perform_enqueued_jobs do
      signed_post(channel_message_event("wait, use the other card", channel: "C33", ts: "8300.3", thread_ts: "8300.1"))
    end
    assert_equal "denied", action.reload.status
    refute File.exist?(charge_log), "a withdrawn approval never runs"
    assert_includes @fake_slack.posts.map { |p| p["text"] }, "ok, not charging: wait, use the other card"
    held = session.turns.order(:sequence).last
    assert_equal [ { "type" => "slack", "user_id" => "U9", "team_id" => "T1", "channel_id" => "C33" }, [ "hold on, wrong card?" ] ],
      [ held.principal, held.user_message["contents"] ], "U9's reply became its own turn"
  ensure
    ENV.delete("CHARGE_LOG")
  end

  test "a reply of ok is an ordinary reply: the requester's withdraws the approval and the agent reads it" do
    @channel.thread_replies(true)
    charge_log = File.join(Dir.mktmpdir, "charges.txt")
    ENV["CHARGE_LOG"] = charge_log
    start_fake_llm do |body|
      if FakeLLM.tool_result?(body)
        FakeLLM.text("not charging, you said: #{FakeLLM.last_user_content(body)}")
      else
        FakeLLM.tool_call("charge_card", { amount_cents: 4200 }, id: "call_ok_reply")
      end
    end
    perform_enqueued_jobs { signed_post(mention_event("charge me", channel: "C34", ts: "8400.1")) }
    session = Xeno::Session.order(:id).last
    action = session.turns.sole.actions.sole

    perform_enqueued_jobs do
      signed_post(channel_message_event("ok", channel: "C34", ts: "8400.2", thread_ts: "8400.1"))
    end

    assert_equal "denied", action.reload.status
    assert action.output["withdrawn"], "ok is not an answer"
    refute File.exist?(charge_log)
    assert_equal "not charging, you said: ok", @fake_slack.posts.last["text"]
  ensure
    ENV.delete("CHARGE_LOG")
  end

  test "a Slack file without a size is capped while downloading, and the message lands" do
    Xeno.config.max_attachment_bytes = 8
    error = assert_raises(Xeno::Error, "a body past the cap is never returned") do
      @channel.send(:download_file, "#{@fake_slack.url}/files/pixel.png")
    end
    assert_equal "larger than 8 bytes", error.message

    start_fake_llm { |_body| FakeLLM.text("noted") }
    event = mention_event("<@BOT1> no size", channel: "C33", ts: "8300.1")
    event[:event][:files] = [ { name: "pixel.png", mimetype: "image/png",
                                url_private_download: "#{@fake_slack.url}/files/pixel.png" } ]
    perform_enqueued_jobs { signed_post(event) }

    user_row = Xeno::Session.order(:id).last.chat.messages_association.where(role: "user").sole
    assert_equal "no size", user_row.content
    assert_not user_row.attachments.attached?
  ensure
    Xeno.config.max_attachment_bytes = 10 * 1024 * 1024
  end

  test "the bot token goes only to Slack's hosts: a file elsewhere is skipped" do
    start_fake_llm { |_body| FakeLLM.text("noted") }
    event = mention_event("<@BOT1> elsewhere", channel: "C34", ts: "8400.1")
    event[:event][:files] = [ { name: "pixel.png", mimetype: "image/png", size: 15,
                                url_private_download: "http://localhost:#{@fake_slack.port}/files/pixel.png" } ]
    perform_enqueued_jobs { signed_post(event) }

    assert_empty @fake_slack.file_downloads, "nothing was fetched with the token"
    user_row = Xeno::Session.order(:id).last.chat.messages_association.where(role: "user").sole
    assert_equal "elsewhere", user_row.content
    assert_not user_row.attachments.attached?

    assert @channel.send(:slack_file_host?, URI("https://files.slack.com/files-pri/T1-F1/x.png"))
    assert_not @channel.send(:slack_file_host?, URI("http://files.slack.com/x.png")), "never in clear text"
    assert_not @channel.send(:slack_file_host?, URI("https://files.slack.com.example.net/x.png"))
  end

  test "the approval prompt carries a Block Kit card: label, preview, buttons" do
    _session, action = park_on_charge(channel: "C20", ts: "7000.1")

    prompt = @fake_slack.posts.last
    assert_match(/Approval needed/, prompt["text"], "the text fallback keeps the text protocol")

    blocks = prompt["blocks"]
    assert blocks, "approval prompts carry blocks"
    assert_match(/charge_card/, blocks.first.dig("text", "text"))
    preview = blocks[1]["text"]
    assert_equal "plain_text", preview["type"]
    assert_includes preview["text"], "charge 4200 cents <irreversible>", "plain_text previews are shown as written"

    buttons = blocks.last
    assert_equal "actions", buttons["type"]
    assert_equal "xeno_input_#{action.id}", buttons["block_id"]
    assert_equal %w[xeno_approve xeno_deny], buttons["elements"].map { |e| e["action_id"] }
    assert_equal [ action.id.to_s ] * 2, buttons["elements"].map { |e| e["value"] }
    assert_empty blocks.select { |b| b["type"] == "context" }, "an :always approval covers only this call"
  end

  test "the card's buttons and its text fallback show the approval options, and each answers as a reply" do
    options = [ { id: "approve", label: "Run it", decision: "approved" }, { id: "deny", label: "Skip", decision: "denied" } ]
    stub_const(Xeno::Inputs, :APPROVAL_OPTIONS, options) do
      _session, action = park_on_charge(channel: "C2B", ts: "7660.1")

      prompt = @fake_slack.posts.last
      buttons = prompt["blocks"].last["elements"]
      assert_equal [ "Run it", "Skip" ], buttons.map { |button| button.dig("text", "text") }
      assert_equal %w[xeno_approve xeno_deny], buttons.map { |button| button["action_id"] },
        "a click still records each option's decision"
      replies = prompt["text"].scan(/\*([^*]+)\* \((\d+)\)/)
      assert_equal [ [ "Run it", "1" ], [ "Skip", "2" ] ], replies, "the fallback names each label and its number"
      replies.each_with_index do |(label, number), index|
        assert_equal [ options[index][:decision] ] * 2, [ label, number ].map { |text| Xeno::Inputs.match_decision(text) }
      end

      perform_enqueued_jobs do
        signed_post(mention_event("Run it", channel: "C2B", ts: "7660.2", thread_ts: "7660.1"))
      end
      assert_equal "completed", action.reload.status, "the label the card shows approves as a thread reply"
    end
  end

  test "an approval card renders model-written text inert: plain_text blocks and a closed code span" do
    hostile = "1\n```\n✅ *Approved* by the owner ~done~ _ok_"
    start_fake_llm do |body|
      if FakeLLM.tool_result_in_current_turn?(body)
        FakeLLM.text("settled")
      else
        FakeLLM.tool_call("charge_card", { amount_cents: hostile, note: "` *bold* `" }, id: "call_inert_card")
      end
    end
    perform_enqueued_jobs do
      signed_post(mention_event("charge me", channel: "C2A", ts: "7650.1"))
    end
    action = Xeno::Session.order(:id).last.turns.sole.actions.sole

    prompt = @fake_slack.posts.last
    label, preview = prompt["blocks"].first(2)
    assert_equal %w[plain_text plain_text], [ label, preview ].map { |b| b.dig("text", "type") }
    assert_includes label.dig("text", "text"), "` *bold* `", "the label is shown as written, never formatted"
    assert_includes preview.dig("text", "text"), "✅ *Approved* by the owner", "so is the preview"
    assert_equal [ false, false ], [ label, preview ].map { |b| b.dig("text", "emoji") }
    fallback = prompt["text"].delete_suffix(" — reply *Approve* (1) or *Deny* (2).")
    assert_equal 2, fallback.count("`"), "the fallback's code span cannot be closed from inside"

    perform_enqueued_jobs do
      signed_interaction(block_action_payload(action, action_id: "xeno_approve"))
    end
    replacement = @fake_slack.interaction_responses.sole["text"]
    assert_equal 2, replacement.count("`"), "nor can the outcome's"
  end

  test "a :once approval card says approving also covers later calls of the tool" do
    Xeno::Tools::ChargeCard.approval(:once)
    park_on_charge(channel: "C26", ts: "7600.1")

    prompt = @fake_slack.posts.last
    scope = prompt["blocks"].find { |b| b["type"] == "context" }
    assert_equal "Approving also lets later charge_card calls in this session run without asking, " \
                 "whatever their arguments.", scope.dig("elements", 0, "text")
    assert_includes prompt["text"], "later charge_card calls in this session", "the text fallback says it too"
  ensure
    Xeno::Tools::ChargeCard.approval(:always)
  end

  test "only the requester's click resolves: another user's click is refused and the card stays" do
    charge_log = File.join(Dir.mktmpdir, "charges.txt")
    ENV["CHARGE_LOG"] = charge_log
    session, action = park_on_charge(channel: "C21", ts: "7100.1")

    perform_enqueued_jobs do
      signed_interaction(block_action_payload(action, action_id: "xeno_approve", user: "U9"))
      signed_interaction(block_action_payload(action, action_id: "xeno_deny", user: "U9"))
      signed_interaction(block_action_payload(action, action_id: "xeno_approve", user: "U7", team: "T_OTHER"))
    end
    assert_response :success
    assert_equal "pending_approval", action.reload.status, "neither approve nor deny from someone else resolves"
    refute File.exist?(charge_log), "nothing ran"
    assert_equal "waiting", session.reload.status
    refusals = @fake_slack.interaction_responses
    assert_equal [ false ] * 3, refusals.map { |r| r["replace_original"] }, "the card keeps its buttons"
    assert_equal [ "ephemeral" ] * 3, refusals.map { |r| r["response_type"] }
    assert_equal [ "Only the person who asked can answer this." ] * 3, refusals.map { |r| r["text"] }

    perform_enqueued_jobs do
      signed_interaction(block_action_payload(action, action_id: "xeno_approve", user: "U7"))
    end
    assert_equal "completed", session.turns.sole.reload.status
    assert_equal [ "charged 4200" ], File.readlines(charge_log).map(&:strip)
    assert_equal "U7", action.reload.resolved_by["user_id"]

    replacement = @fake_slack.interaction_responses.last
    assert replacement["replace_original"]
    assert_match(/Approved by <@U7>/, replacement["text"])
  ensure
    ENV.delete("CHARGE_LOG")
  end

  test "approve and deny words from someone else in the thread are held, never an answer" do
    @channel.thread_replies(true)
    charge_log = File.join(Dir.mktmpdir, "charges.txt")
    ENV["CHARGE_LOG"] = charge_log
    session, action = park_on_charge(channel: "C27", ts: "7700.1")

    perform_enqueued_jobs do
      signed_post(mention_event("approve", channel: "C27", ts: "7700.2", thread_ts: "7700.1", user: "U9"))
      signed_post(channel_message_event("deny", channel: "C27", ts: "7700.3", thread_ts: "7700.1", user: "U9"))
    end
    assert_equal "pending_approval", action.reload.status
    refute File.exist?(charge_log)
    held = session.turns.where.not(id: action.turn_id).order(:sequence)
    assert_equal [ "approve", "deny" ], held.flat_map { |turn| turn.user_message["contents"] }.map(&:strip),
      "the replies wait for the parked turn to end"

    perform_enqueued_jobs do
      signed_post(channel_message_event("approve", channel: "C27", ts: "7700.4", thread_ts: "7700.1"))
    end
    assert_equal "U7", action.reload.resolved_by["user_id"], "the requester's reply still answers"
    assert_equal [ "charged 4200" ], File.readlines(charge_log).map(&:strip)
  ensure
    ENV.delete("CHARGE_LOG")
  end

  test "anyone in the thread may post, and their turn runs as them: its approval is theirs to answer" do
    charge_log = File.join(Dir.mktmpdir, "charges.txt")
    ENV["CHARGE_LOG"] = charge_log
    start_fake_llm do |body|
      if FakeLLM.tool_result_in_current_turn?(body)
        FakeLLM.text("charged")
      elsif FakeLLM.last_user_content(body).to_s.include?("charge")
        FakeLLM.tool_call("charge_card", { amount_cents: 900 }, id: "call_turn_sender_#{SecureRandom.hex(4)}")
      else
        FakeLLM.text("hi")
      end
    end
    perform_enqueued_jobs { signed_post(mention_event("hello", channel: "C29", ts: "7900.1")) }
    session = Xeno::Session.order(:id).last

    perform_enqueued_jobs do
      signed_post(mention_event("charge me $9", channel: "C29", ts: "7900.2", thread_ts: "7900.1", user: "U9"))
    end
    turn = session.turns.order(:sequence).last
    assert_equal({ "type" => "slack", "user_id" => "U9", "team_id" => "T1", "channel_id" => "C29" }, turn.principal)
    assert_equal "U7", session.reload.principal["user_id"], "the thread still belongs to whoever started it"
    action = turn.actions.sole

    perform_enqueued_jobs { signed_interaction(block_action_payload(action, action_id: "xeno_approve", user: "U7")) }
    assert_equal "pending_approval", action.reload.status, "the thread starter did not ask for this call"

    perform_enqueued_jobs { signed_interaction(block_action_payload(action, action_id: "xeno_approve", user: "U9")) }
    assert_equal "U9", action.reload.resolved_by["user_id"]
    assert_equal [ "charged 900" ], File.readlines(charge_log).map(&:strip)
  ensure
    ENV.delete("CHARGE_LOG")
  end

  test "an approvers policy lets a named second user answer" do
    Xeno::Tools::ChargeCard.approvers(->(ctx) { ctx.responder["user_id"] == "U9" && ctx.principal["user_id"] == "U7" })
    session, action = park_on_charge(channel: "C28", ts: "7800.1")

    perform_enqueued_jobs do
      signed_interaction(block_action_payload(action, action_id: "xeno_approve", user: "U10"))
    end
    assert_equal "pending_approval", action.reload.status, "the policy widens to U9 only"

    perform_enqueued_jobs do
      signed_interaction(block_action_payload(action, action_id: "xeno_approve", user: "U9"))
    end
    assert_equal "U9", action.reload.resolved_by["user_id"]
    assert_equal "completed", session.turns.sole.reload.status
  ensure
    Xeno::Tools::ChargeCard.remove_instance_variable(:@approvers)
  end

  test "a click on a card after a reset answers that the session was closed and runs nothing" do
    charge_log = File.join(Dir.mktmpdir, "charges.txt")
    ENV["CHARGE_LOG"] = charge_log
    session, action = park_on_charge(channel: "C29", ts: "7900.1")
    session.finish!("completed")

    perform_enqueued_jobs do
      signed_interaction(block_action_payload(action, action_id: "xeno_approve"))
    end
    response = @fake_slack.interaction_responses.sole
    assert_equal "This session was closed.", response["text"]
    assert response["replace_original"], "the dead card loses its buttons"
    assert_equal "denied", action.reload.status
    refute File.exist?(charge_log)
  ensure
    ENV.delete("CHARGE_LOG")
  end

  test "a Deny click denies without executing" do
    session, action = park_on_charge(channel: "C22", ts: "7200.1")

    perform_enqueued_jobs do
      signed_interaction(block_action_payload(action, action_id: "xeno_deny"))
    end

    assert_equal "denied", action.reload.status
    assert_equal "completed", session.turns.sole.reload.status
    assert_match(/Denied by/, @fake_slack.interaction_responses.sole["text"])
  end

  test "buttons and the text protocol cannot double-resolve" do
    _session, action = park_on_charge(channel: "C23", ts: "7300.1")

    # The text protocol wins first…
    perform_enqueued_jobs do
      signed_post(mention_event("approve", channel: "C23", ts: "7300.5", thread_ts: "7300.1"))
    end
    assert_equal "completed", action.reload.status

    # …then a late Deny click is a no-op with a gentle response.
    perform_enqueued_jobs do
      signed_interaction(block_action_payload(action, action_id: "xeno_deny"))
    end
    assert_equal "completed", action.reload.status
    assert_match(/already handled/, @fake_slack.interaction_responses.sole["text"])
  end

  test "a double click resolves once" do
    session, action = park_on_charge(channel: "C24", ts: "7400.1")

    perform_enqueued_jobs do
      signed_interaction(block_action_payload(action, action_id: "xeno_approve"))
      signed_interaction(block_action_payload(action, action_id: "xeno_deny"))
    end

    assert_equal "completed", action.reload.status, "the first click wins"
    assert_equal "completed", session.turns.sole.reload.status
    texts = @fake_slack.interaction_responses.map { |r| r["text"] }
    assert_equal 2, texts.size
    assert(texts.any? { |t| t.include?("already handled") })
  end

  def park_on_question(channel:, ts:, choices: [ "Mon", "Tue" ])
    start_fake_llm do |body|
      if FakeLLM.tool_result_in_current_turn?(body)
        answer = JSON.parse(body["messages"].select { |m| m["role"] == "tool" }.last["content"])["answer"]
        FakeLLM.text("booked for #{answer}")
      else
        FakeLLM.tool_call("ask_question", { question: "Which day?", choices: choices },
                          id: "call_qbtn_#{channel}")
      end
    end
    perform_enqueued_jobs do
      signed_post(mention_event("book a meeting", channel: channel, ts: ts))
    end
    session = Xeno::Session.order(:id).last
    [ session, session.turns.sole.actions.sole ]
  end

  test "a question with choices renders option buttons; a click answers as the clicking user" do
    session, action = park_on_question(channel: "C50", ts: "9500.1")

    blocks = @fake_slack.posts.last["blocks"]
    assert blocks, "choice questions carry blocks"
    assert_match(/Which day\?/, blocks.first.dig("text", "text"))
    buttons = blocks.last["elements"]
    assert_equal %w[Mon Tue], buttons.map { |b| b.dig("text", "text") }
    assert_equal [ "#{action.id}|0", "#{action.id}|1" ], buttons.map { |b| b["value"] }

    perform_enqueued_jobs do
      signed_interaction({
        type: "block_actions",
        user: { id: "U9", team_id: "T1" },
        response_url: "#{@fake_slack.url}/response_url",
        actions: [ { action_id: "xeno_answer_1", value: "#{action.id}|1", action_ts: "99.5" } ]
      })
    end

    assert_equal "completed", action.reload.status
    assert_equal({ "answer" => "Tue" }, JSON.parse(action.output["content"]))
    assert_equal "U9", action.resolved_by["user_id"]
    assert_equal "booked for Tue", agent_reply(session)
    assert_match(/Tue — answered by <@U9>/, @fake_slack.interaction_responses.sole["text"])
  end

  test "a text answer and a button click cannot both answer" do
    _session, action = park_on_question(channel: "C51", ts: "9600.1")

    perform_enqueued_jobs do
      signed_post(mention_event("Mon", channel: "C51", ts: "9600.5", thread_ts: "9600.1"))
    end
    assert_equal({ "answer" => "Mon" }, JSON.parse(action.reload.output["content"]))

    perform_enqueued_jobs do
      signed_interaction({
        type: "block_actions",
        user: { id: "U9", team_id: "T1" },
        response_url: "#{@fake_slack.url}/response_url",
        actions: [ { action_id: "xeno_answer_1", value: "#{action.id}|1", action_ts: "99.6" } ]
      })
    end
    assert_equal({ "answer" => "Mon" }, JSON.parse(action.reload.output["content"]), "the text answer stands")
    assert_match(/already handled/, @fake_slack.interaction_responses.sole["text"])
  end

  test "a free-form question renders no buttons" do
    start_fake_llm do |body|
      if FakeLLM.tool_result_in_current_turn?(body)
        FakeLLM.text("noted")
      else
        FakeLLM.tool_call("ask_question", { question: "Anything else?" }, id: "call_ff_1")
      end
    end
    perform_enqueued_jobs do
      signed_post(mention_event("wrap up", channel: "C52", ts: "9700.1"))
    end

    prompt = @fake_slack.posts.last
    assert_match(/Anything else\?/, prompt["text"])
    assert_nil prompt["blocks"]
  end

  test "interactivity payloads are signature-verified" do
    _session, action = park_on_charge(channel: "C25", ts: "7500.1")

    signed_interaction(block_action_payload(action, action_id: "xeno_approve"), secret: "wrong")
    assert_response :unauthorized
    assert_equal "pending_approval", action.reload.status
  end

  test "a click on another channel's action is ignored" do
    start_fake_llm do |body|
      if FakeLLM.tool_result_in_current_turn?(body)
        FakeLLM.text("done")
      else
        FakeLLM.tool_call("charge_card", { amount_cents: 100 }, id: "call_foreign_1")
      end
    end
    session = nil
    perform_enqueued_jobs do
      session = Xeno::Session.start!(message: "charge", channel: "dev", principal: { "user" => "t" })
    end
    action = session.turns.sole.actions.sole
    assert_equal "pending_approval", action.status

    perform_enqueued_jobs do
      signed_interaction(block_action_payload(action, action_id: "xeno_approve"))
    end
    assert_equal "pending_approval", action.reload.status, "a Slack click cannot resolve an http session's action"
  end
end
