# frozen_string_literal: true

require 'securerandom'
require_relative 'base'

module PingRoom
  # `client.attachments`: upload, read and discard private files.
  #
  # Upload first, then pass the returned ids to Client#broadcast or
  # Questions#ask as `attachment_ids`. Bytes never travel inside a JSON Ping
  # body. An upload that is never attached expires on its own after 24 hours.
  # Each file must be 1 byte to 5 MiB with an md, pdf, html, txt, jpg, jpeg,
  # png or zip filename; a Ping or Question accepts at most four ids.
  #
  # Uploading needs the bound account to hold Pro (the API answers 402
  # `pro_required` otherwise). Reading and deleting are not gated.
  class Attachments < Namespace
    # The server's cap per uploaded file; a larger body is a 413 the server
    # answers before reading it.
    MAX_BYTES = 5 * 1024 * 1024

    # Upload one file and get back its metadata Hash (`id`, `filename`,
    # `mime_type`, `size_bytes`, `created_at`); the id is what a send claims.
    #
    #   content:      the file's bytes as a String, or an IO (a File) read to its end
    #   filename:     the display name; its extension must be an accepted type
    #   content_type: the type of the multipart part (default application/octet-stream)
    def upload(content:, filename:, content_type: nil)
      Guards.require_non_empty(filename, 'filename')
      bytes = read_bytes(content)
      if bytes.bytesize > MAX_BYTES
        raise Error.new('Attachments are at most 5 MiB each.', code: 'attachment_too_large', status: 413)
      end

      boundary = "----pingroom-ruby-#{SecureRandom.hex(16)}"
      body = multipart_body(boundary, Guards.as_utf8(filename, 'filename'), content_type, bytes)
      result = @http.request('POST', '/api/agent/attachments', body: body,
                                                               content_type: "multipart/form-data; boundary=#{boundary}")
      unless result.is_a?(Hash) && result['attachment'].is_a?(Hash)
        raise Error.new('PingRoom returned an invalid attachment response.', code: 'invalid_response')
      end

      result['attachment']
    end

    # The raw bytes of an attachment this credential is allowed to see, as a
    # PingRoom::Transport::Response (`status`, `headers` with lower-case keys,
    # `body` as a binary String). A refusal still raises.
    def content(attachment_id)
      Guards.require_non_empty(attachment_id, 'attachment_id')
      @http.raw('GET', "/api/agent/attachments/#{Guards.enc(attachment_id)}/content")
    end

    # The listing of a `.zip`'s contents, recorded when it was uploaded:
    # `{ 'entries', 'total_entries', 'truncated', 'total_uncompressed_bytes' }`.
    # Returns nil for a non-archive, and for an archive whose central directory
    # did not parse. Nothing decompresses the file to produce this, so the
    # sizes are what the archive claims.
    def manifest(attachment_id)
      Guards.require_non_empty(attachment_id, 'attachment_id')
      result = @http.request('GET', "/api/agent/attachments/#{Guards.enc(attachment_id)}/manifest")
      result.is_a?(Hash) ? result['manifest'] : nil
    end

    # Discard an upload that has not been attached to a Ping yet. Returns nil.
    def delete(attachment_id)
      Guards.require_non_empty(attachment_id, 'attachment_id')
      @http.request('DELETE', "/api/agent/attachments/#{Guards.enc(attachment_id)}")
      nil
    end

    private

    def read_bytes(content)
      if content.is_a?(String)
        content.b
      elsif content.respond_to?(:read)
        content.binmode if content.respond_to?(:binmode)
        content.read.to_s.b
      else
        raise Error.new('`content` must be a String of bytes or an IO.', code: 'invalid_request')
      end
    end

    # One `file` part, encoded as a browser's FormData encodes it: quotes and
    # line breaks in the filename are percent-encoded.
    def multipart_body(boundary, filename, content_type, bytes)
      safe_name = filename.gsub('"', '%22').gsub("\r", '%0D').gsub("\n", '%0A')
      type = content_type.nil? || content_type.empty? ? 'application/octet-stream' : content_type
      type = type.gsub(/[\r\n]/, '')
      head = "--#{boundary}\r\n" \
             "Content-Disposition: form-data; name=\"file\"; filename=\"#{safe_name}\"\r\n" \
             "Content-Type: #{type}\r\n\r\n"
      head.b + bytes + "\r\n--#{boundary}--\r\n".b
    end
  end
end
