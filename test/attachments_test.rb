# frozen_string_literal: true

require_relative 'test_helper'
require 'stringio'

# Expectations come from sdk/test/attachments.test.mjs.
class AttachmentsTest < Minitest::Test
  ATTACHMENT = { 'id' => 'att_1', 'filename' => 'brief.pdf', 'mime_type' => 'application/pdf', 'size_bytes' => 5,
                 'created_at' => '2026-08-10T08:00:00Z' }.freeze

  def parts_of(request)
    boundary = request.headers['Content-Type'][/boundary=(.+)\z/, 1]
    refute_nil boundary
    request.body.b.split("--#{boundary}".b)
  end

  def test_upload_posts_multipart_and_lets_the_boundary_ride_in_the_content_type
    client, transport = client(status: 201, body: { 'attachment' => ATTACHMENT })
    attachment = client.attachments.upload(content: "%PDF-\x00\xFF".b, filename: 'brief.pdf', content_type: 'application/pdf')
    assert_equal 'att_1', attachment['id']
    request = transport.last
    assert_equal 'POST', request.http_method
    assert_equal '/api/agent/attachments', path_of(request)
    assert_match(%r{\Amultipart/form-data; boundary=----pingroom-ruby-[0-9a-f]{32}\z}, request.headers['Content-Type'])
    assert_equal "Bearer #{TOKEN}", request.headers['Authorization']
    body = request.body.b
    assert_includes body, "Content-Disposition: form-data; name=\"file\"; filename=\"brief.pdf\"\r\n".b
    assert_includes body, "Content-Type: application/pdf\r\n\r\n%PDF-\x00\xFF\r\n".b
    assert body.end_with?("--\r\n".b)
  end

  def test_the_default_part_type_is_octet_stream_and_unsafe_filenames_are_encoded
    client, transport = client(status: 201, body: { 'attachment' => ATTACHMENT })
    client.attachments.upload(content: 'notes', filename: "a\"b\r\nc é.txt")
    body = transport.last.body
    assert_includes body, "filename=\"a%22b%0D%0Ac é.txt\"\r\n".b
    assert_includes body, "Content-Type: application/octet-stream\r\n\r\nnotes\r\n".b
  end

  def test_content_may_be_an_io
    client, transport = client(status: 201, body: { 'attachment' => ATTACHMENT })
    client.attachments.upload(content: StringIO.new('from io'), filename: 'a.txt')
    assert_includes transport.last.body, "\r\n\r\nfrom io\r\n".b
    assert_error('invalid_request') { client.attachments.upload(content: 42, filename: 'a.txt') }
    assert_error('invalid_request') { client.attachments.upload(content: nil, filename: 'a.txt') }
  end

  def test_an_upload_over_5_mib_is_refused_before_any_bytes_travel
    client, transport = client(status: 201, body: { 'attachment' => ATTACHMENT })
    error = assert_error('attachment_too_large', status: 413) do
      client.attachments.upload(content: 'x' * ((5 * 1024 * 1024) + 1), filename: 'big.txt')
    end
    assert_equal 'Attachments are at most 5 MiB each.', error.message
    assert_empty transport.requests
    client.attachments.upload(content: 'x' * (5 * 1024 * 1024), filename: 'ok.txt')
    assert_equal 1, transport.requests.size
    assert_error('invalid_request') { client.attachments.upload(content: 'x', filename: ' ') }
    assert_includes PingRoom::REQUEST_LIMIT_ERROR_CODES, 'attachment_too_large'
  end

  def test_a_402_upload_surfaces_the_pro_gate
    client, = client(status: 402, body: { 'error' => 'pro_required', 'code' => 'pro_required', 'message' => 'Ping attachments are a Pro feature.' })
    assert_error('pro_required', status: 402) { client.attachments.upload(content: 'notes', filename: 'notes.txt') }
  end

  def test_manifest_returns_a_zip_listing_and_nil_for_a_non_archive
    manifest = { 'entries' => [{ 'name' => 'src', 'size_bytes' => nil, 'is_directory' => true }], 'total_entries' => 1,
                 'truncated' => false, 'total_uncompressed_bytes' => 0 }
    client, transport = client do |request, _n|
      TestSupport.response(body: { 'manifest' => request.url.include?('att_zip') ? manifest : nil })
    end
    assert_equal manifest, client.attachments.manifest('att_zip')
    assert_nil client.attachments.manifest('att_pdf')
    assert_equal '/api/agent/attachments/att_zip/manifest', path_of(transport.requests[0])
  end

  def test_content_returns_the_raw_response_but_still_raises_on_a_refusal
    client, transport = client { |request, _n| request.url.include?('att_gone') ? TestSupport.response(status: 404, body: { 'message' => 'Not found' }) : TestSupport.response(body: "%PDF-\xFF".b, headers: { 'Content-Type' => 'application/pdf' }) }
    response = client.attachments.content('att_1')
    assert_equal 'application/pdf', response.header('Content-Type')
    assert_equal "%PDF-\xFF".b, response.body.b
    assert_equal '*/*', transport.last.headers['Accept']
    assert_error(nil, status: 404) { client.attachments.content('att_gone') }
    assert_error('invalid_request') { client.attachments.content('') }
  end

  def test_delete_sends_delete_and_returns_nil
    client, transport = client(status: 204)
    assert_nil client.attachments.delete('att 1')
    assert_equal ['DELETE', '/api/agent/attachments/att%201'], [transport.last.http_method, path_of(transport.last)]
    assert_error('invalid_request') { client.attachments.delete('') }
  end
end
