# frozen_string_literal: true

module Xeno
  # Inbound files: uploads (HTTP, dev UI) and channel files (Slack) become ActiveStorage blobs,
  # ride the message payload as blob ids — a durable reference, never bytes in a JSON column —
  # and reach the model as RubyLLM attachments when the transcript row is written. Caps are
  # config.max_attachment_bytes and config.attachment_content_types; both checked before a byte
  # is stored.
  #
  # Requires ActiveStorage. Standalone mode sets it up at boot (Disk service under storage/);
  # a mounted app runs `bin/rails active_storage:install` once.
  module Attachments
    module_function

    def available?
      defined?(ActiveStorage::Blob) && ActiveStorage::Blob.table_exists?
    rescue ActiveRecord::ActiveRecordError
      false
    end

    # Stores one file after validating the caps. +io+ is anything IO-ish; +byte_size+ lets
    # callers validate a claimed size before paying for the read.
    def store!(io:, filename:, content_type:, byte_size:)
      unless available?
        raise Xeno::Error, "attachments need ActiveStorage — standalone sets it up at boot; " \
                           "in a mounted app run `bin/rails active_storage:install` and migrate"
      end
      validate!(filename: filename, content_type: content_type, byte_size: byte_size)
      ActiveStorage::Blob.create_and_upload!(io: io, filename: filename.to_s, content_type: content_type)
    end

    # Uploaded files from a controller (multipart `files`), stored in order. Every file is
    # checked against the caps before the first is stored, and a failure while storing purges
    # what was stored, so a rejected request keeps no bytes.
    def store_uploads!(uploads)
      uploads = Array(uploads).reject(&:blank?)
      validate_count!(uploads.size)
      uploads.each do |upload|
        validate!(filename: upload.original_filename, content_type: upload.content_type, byte_size: upload.size)
      end

      stored = []
      uploads.each do |upload|
        stored << store!(io: upload, filename: upload.original_filename,
                         content_type: upload.content_type, byte_size: upload.size)
      end
      stored
    rescue StandardError
      purge!(stored)
      raise
    end

    def validate_count!(count)
      limit = Xeno.config.max_attachments_per_message
      return unless limit && count > limit

      raise Xeno::Error, "too many files (#{count}; limit #{limit} per message)"
    end

    # Deletes blobs nothing will reference, such as the uploads of a rejected request.
    def purge!(blobs)
      Array(blobs).each(&:purge)
    end

    # The blobs a message payload carries.
    def blobs_of(content)
      resolve(blob_ids_of(content))
    end

    def validate!(filename:, content_type:, byte_size:)
      limit = Xeno.config.max_attachment_bytes
      if limit && byte_size.to_i > limit
        raise Xeno::Error, "#{filename} is too large (#{byte_size} bytes; limit #{limit})"
      end

      allowed = Xeno.config.attachment_content_types
      if allowed && allowed.none? { |type| type_match?(type, content_type) }
        raise Xeno::Error, "#{filename}: #{content_type} is not an accepted type " \
                           "(config.attachment_content_types)"
      end
    end

    # The message payload for +text+ plus stored blobs: a plain string when there are none, so
    # existing payloads stay byte-identical.
    def payload(text, blobs)
      return text if blobs.blank?

      { "text" => text.to_s, "blob_ids" => blobs.map(&:id) }
    end

    def text_of(content)
      content.is_a?(Hash) ? (content["text"] || content[:text]).to_s : content
    end

    def blob_ids_of(content)
      content.is_a?(Hash) ? Array(content["blob_ids"] || content[:blob_ids]) : []
    end

    # Writes one user message into the transcript, with its attachments when it has any. The
    # blobs resolve fresh from their ids, so a deferred turn staged in another process works.
    def append_user_message!(chat, content)
      blobs = resolve(blob_ids_of(content))
      if blobs.any?
        chat.add_message(role: :user, content: text_of(content), attachments: blobs)
      else
        chat.add_message(role: :user, content: text_of(content))
      end
    end

    def resolve(blob_ids)
      return [] if blob_ids.blank? || !available?

      ActiveStorage::Blob.where(id: blob_ids).to_a
    end

    # "image/*" style entries match by prefix; anything else matches exactly.
    def type_match?(allowed, content_type)
      if allowed.end_with?("/*")
        content_type.to_s.start_with?(allowed[0..-2])
      else
        allowed == content_type
      end
    end
  end
end
