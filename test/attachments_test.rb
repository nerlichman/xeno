# frozen_string_literal: true

require "test_helper"

# Inbound attachments: HTTP multipart and dev UI uploads, the caps, payload plumbing through
# staging/deferral, and the compaction hygiene rule. The Slack path is covered in
# slack_channel_test.
class AttachmentsTest < ActionDispatch::IntegrationTest
  include ActiveJob::TestHelper

  setup do
    Xeno.config.authenticate = ->(request) do
      request.headers["Authorization"] == "Bearer test-key" && { "user" => "api-client" }
    end
  end

  teardown do
    Xeno.config.authenticate = nil
    Xeno.config.max_attachment_bytes = 10 * 1024 * 1024
    Xeno.config.max_attachments_per_message = 10
  end

  AUTH = { "Authorization" => "Bearer test-key" }.freeze

  def png_upload(name: "pixel.png", content: "\x89PNG-not-really".b)
    Rack::Test::UploadedFile.new(StringIO.new(content), "image/png", true, original_filename: name)
  end

  test "a multipart create stores the file, attaches it to the user row, and the model sees it" do
    seen_parts = nil
    start_fake_llm do |body|
      seen_parts = body["messages"].filter_map { |m| m["content"] if m["content"].is_a?(Array) }.flatten
      FakeLLM.text("got your file")
    end

    perform_enqueued_jobs do
      post "/agent/v1/sessions",
        params: { message: "look at this", files: [ png_upload ] },
        headers: AUTH
    end
    assert_response :created

    session = Xeno::Session.order(:id).last
    user_row = session.chat.messages_association.where(role: "user").sole
    assert user_row.attachments.attached?
    assert_equal "pixel.png", user_row.attachments.sole.filename.to_s

    assert seen_parts&.any? { |part| part["type"] == "image_url" },
           "the attachment must reach the provider payload"

    received = session.events.find_by(event_type: "message.received")
    assert_equal "look at this", received.data["content"]
    assert_equal 1, received.data["attachments"]
  end

  test "the size cap rejects the request before anything is stored" do
    Xeno.config.max_attachment_bytes = 4
    blob_count = ActiveStorage::Blob.count

    post "/agent/v1/sessions",
      params: { message: "too big", files: [ png_upload(content: "0123456789") ] },
      headers: AUTH

    assert_response :unprocessable_entity
    assert_match(/too large/, JSON.parse(response.body)["error"])
    assert_equal blob_count, ActiveStorage::Blob.count
    assert_nil Xeno::Session.find_by(channel: "http", status: "running")
  end

  test "a rejected create keeps no uploaded bytes, whichever check rejects it" do
    start_fake_llm
    post "/agent/v1/sessions", params: { message: "one", continuation_token: "http:taken" }, as: :json, headers: AUTH
    assert_response :created
    blob_count = ActiveStorage::Blob.count

    post "/agent/v1/sessions",
      params: { message: "hi", continuation_token: "slack:C1:1.1", files: [ png_upload ] }, headers: AUTH
    assert_response :unprocessable_entity, "a bad token namespace"

    post "/agent/v1/sessions",
      params: { message: "hi", continuation_token: "http:taken", files: [ png_upload ] }, headers: AUTH
    assert_response :conflict, "a token another session holds"

    Xeno.config.max_attachment_bytes = 12
    post "/agent/v1/sessions",
      params: { message: "hi", files: [ png_upload(content: "small"), png_upload(content: "0123456789abcdef") ] },
      headers: AUTH
    assert_response :unprocessable_entity, "a later file over the cap"

    assert_equal blob_count, ActiveStorage::Blob.count
  end

  test "a message may carry at most max_attachments_per_message files" do
    Xeno.config.max_attachments_per_message = 2
    blob_count = ActiveStorage::Blob.count

    post "/agent/v1/sessions", params: { message: "hi", files: Array.new(3) { png_upload } }, headers: AUTH

    assert_response :unprocessable_entity
    assert_match(/too many files \(3; limit 2 per message\)/, JSON.parse(response.body)["error"])
    assert_equal blob_count, ActiveStorage::Blob.count
  end

  test "the type allow list rejects unexpected content types" do
    upload = Rack::Test::UploadedFile.new(StringIO.new("MZ"), "application/x-msdownload", true,
                                          original_filename: "setup.exe")
    post "/agent/v1/sessions", params: { message: "run this", files: [ upload ] }, headers: AUTH

    assert_response :unprocessable_entity
    assert_match(/not an accepted type/, JSON.parse(response.body)["error"])
  end

  test "a deferred (queued) message keeps its attachments through the drain" do
    blob = Xeno::Attachments.store!(io: StringIO.new("data"), filename: "note.txt",
                                    content_type: "text/plain", byte_size: 4)
    start_fake_llm { |_body| FakeLLM.text("ok") }
    definition = TestDefinition.new
    session = Xeno::Session.open!(message: "first", definition: definition)
    first_turn = session.turns.sole

    # Queue a message with a file while the first turn is still active, then run both turns.
    session.receive_message!(Xeno::Attachments.payload("second with file", [ blob ]), steer: false)
    assert_equal :completed, Xeno::TurnRunner.new(first_turn, definition: definition).run

    second_turn = session.turns.order(:sequence).last
    assert second_turn.transcript_deferred?
    assert_equal [ blob.id ], second_turn.user_message["contents"].last["blob_ids"]

    assert_equal :completed, Xeno::TurnRunner.new(second_turn, definition: definition).run
    user_row = session.chat.messages_association.where(role: "user").order(:id).last
    assert_equal "second with file", user_row.content
    assert_equal "note.txt", user_row.attachments.sole.filename.to_s
  end

  test "the dev UI uploads through the same caps" do
    ENV["XENO_DEV_ROUTES"] = "1"
    start_fake_llm { |_body| FakeLLM.text("noted") }

    perform_enqueued_jobs do
      post "/agent/dev/sessions", params: { message: "with file", files: [ png_upload ] }
    end
    follow_redirect!
    assert_match(/pixel\.png/, response.body)
  ensure
    ENV.delete("XENO_DEV_ROUTES")
  end

  test "a repurposed row purges its attachments — a summary must not replay them" do
    blob = Xeno::Attachments.store!(io: StringIO.new("data"), filename: "old.txt",
                                    content_type: "text/plain", byte_size: 4)
    start_fake_llm { |_body| FakeLLM.text("ok") }
    definition = TestDefinition.new
    session = Xeno::Session.open!(message: Xeno::Attachments.payload("hello", [ blob ]),
                                  definition: definition)
    assert_equal :completed, Xeno::TurnRunner.new(session.turns.sole, definition: definition).run

    row = session.chat.messages_association.where(role: "user").sole
    assert row.attachments.attached?

    row.repurpose!(role: "user", content: "[summary]")
    assert_not row.reload.attachments.attached?
  end
end
