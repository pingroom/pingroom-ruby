# frozen_string_literal: true

require_relative 'test_helper'
require 'openssl'
require 'stringio'

# Expectations come from sdk/test/webhooks.test.mjs and client-hardening.test.mjs.
class WebhookTest < Minitest::Test
  SECRET = 'whsec_test_123'
  RAW_BODY = JSON.generate('event' => 'ping', 'notification_id' => 'n1', 'message' => 'hi')
  NOW = 1_800_000_000
  TIMESTAMP = NOW.to_s
  DELIVERY = 'delivery-test-1'
  HOOK = 'https://api.pingroom.io/api/webhooks/AB12/secret'

  def hmac(message, secret = SECRET)
    OpenSSL::HMAC.hexdigest('SHA256', secret, message)
  end

  def v1(body = RAW_BODY, timestamp = TIMESTAMP)
    hmac("#{timestamp}.".b + body.b)
  end

  def v2(body = RAW_BODY, timestamp = TIMESTAMP, delivery = DELIVERY)
    hmac("v2\n#{timestamp}\n#{delivery}\n".b + body.b)
  end

  def verify(**options)
    PingRoom::Webhook.verify_signature(payload: RAW_BODY, secret: SECRET, timestamp: TIMESTAMP, now: NOW, **options)
  end

  # ---- verify_signature --------------------------------------------------

  def test_a_valid_legacy_signature_with_and_without_the_prefix
    assert verify(signature: "sha256=#{v1}")
    assert verify(signature: v1)
    assert verify(signature: " sha256=#{v1.upcase} ")
  end

  def test_a_valid_v2_signature_binds_the_delivery_id
    assert verify(signature_v2: v2, delivery_id: DELIVERY)
    assert verify(signature_v2: "sha256=#{v2}", delivery_id: DELIVERY)
  end

  def test_a_failing_v2_never_downgrades_to_a_valid_v1
    refute verify(signature: v1, signature_v2: '0' * 64, delivery_id: DELIVERY)
  end

  def test_changing_only_the_delivery_id_breaks_v2_but_not_v1
    assert verify(signature: v1, delivery_id: 'delivery-tampered')
    refute verify(signature: v1, signature_v2: v2, delivery_id: 'delivery-tampered')
  end

  def test_v2_needs_a_safe_delivery_id
    [nil, '', "delivery\ninjected", 'a' * 256, 'with space', 5].each do |id|
      refute verify(signature: v1, signature_v2: v2, delivery_id: id), id.inspect
    end
    assert verify(signature_v2: v2('x', TIMESTAMP, 'a' * 255), payload: 'x', delivery_id: 'a' * 255)
  end

  def test_require_v2_refuses_a_v1_only_delivery_and_a_replay_under_a_new_delivery_id
    replay = { signature: v1, delivery_id: 'delivery-replayed' }
    assert verify(**replay)
    refute verify(**replay, require_v2: true)
    refute verify(**replay, signature_v2: nil, require_v2: true)
    delivery = { signature: v1, signature_v2: v2, delivery_id: DELIVERY, require_v2: true }
    assert verify(**delivery)
    refute verify(**delivery, delivery_id: 'delivery-tampered')
    refute verify(**delivery, signature_v2: '0' * 64)
  end

  def test_a_signature_of_the_wrong_scheme_never_verifies
    # A v2 value offered as the legacy signature, and a v1 value offered as v2.
    refute verify(signature: v2, delivery_id: DELIVERY)
    refute verify(signature_v2: v1, delivery_id: DELIVERY)
    refute verify(signature: v2, signature_v2: v2, delivery_id: 'other')
    refute verify(signature_v2: v2, delivery_id: DELIVERY, secret: 'a-different-secret')
  end

  def test_the_body_is_bytes_not_characters
    bytes = [0xff, 0xfe, 0x00, 0x61].pack('C*')
    assert verify(payload: bytes, signature: v1(bytes))
    assert verify(payload: bytes, signature_v2: v2(bytes), delivery_id: DELIVERY)
    # The same bytes tagged UTF-8 or binary verify alike.
    assert verify(payload: RAW_BODY.dup.force_encoding('UTF-8'), signature_v2: v2, delivery_id: DELIVERY)
    assert verify(payload: RAW_BODY.b, signature_v2: v2, delivery_id: DELIVERY)
    multibyte = JSON.generate('note' => 'héllo ✅')
    assert verify(payload: multibyte, signature_v2: v2(multibyte), delivery_id: DELIVERY)
    assert verify(payload: multibyte.b, signature_v2: v2(multibyte), delivery_id: DELIVERY)
  end

  def test_a_tampered_body_timestamp_or_secret_fails
    refute verify(payload: "#{RAW_BODY} ", signature: v1)
    refute verify(payload: RAW_BODY.sub('hi', 'ho'), signature_v2: v2, delivery_id: DELIVERY)
    refute verify(signature: v1, timestamp: (NOW - 1).to_s)
    refute verify(signature: v1, timestamp: nil)
    refute verify(signature: v1, secret: 'nope')
    refute verify(signature: v1, secret: '')
    refute verify(signature: v1, secret: nil)
  end

  def test_missing_or_malformed_signatures_fail
    refute verify(signature: nil)
    refute verify(signature: '')
    refute verify(signature: 'sha256=zzzz')
    refute verify(signature: v1[0, 63])
    refute verify(signature: "#{v1}0")
    refute verify(signature_v2: 'sha256=zzzz', signature: v1, delivery_id: DELIVERY)
    refute verify(signature: 5)
  end

  def test_timestamps_are_digits_in_a_safe_range
    ['abc', '1.5', '-1', '', ' ', '1e9', '9007199254740992', "12\n34"].each do |stamp|
      refute verify(signature: v1(RAW_BODY, stamp), timestamp: stamp, max_age_seconds: Float::INFINITY), stamp.inspect
    end
    assert verify(signature: v1, timestamp: " #{TIMESTAMP}\n")
    assert verify(signature: v1, timestamp: NOW)
  end

  def test_the_default_and_custom_replay_windows
    old = (NOW - 301).to_s
    signature = v1(RAW_BODY, old)
    refute verify(signature: signature, timestamp: old)
    assert verify(signature: signature, timestamp: old, max_age_seconds: 600)
    fresh = (NOW - 300).to_s
    assert verify(signature: v1(RAW_BODY, fresh), timestamp: fresh)
    future = (NOW + 301).to_s
    refute verify(signature: v1(RAW_BODY, future), timestamp: future)
    refute verify(signature: v1, max_age_seconds: -1)
    refute verify(signature: v1, max_age_seconds: Float::NAN)
    refute verify(signature: v1, max_age_seconds: nil)
    assert verify(signature: v1(RAW_BODY, TIMESTAMP), now: Time.at(NOW))
    refute verify(signature: v1, now: NOW + 1000)
  end

  def test_the_wall_clock_is_the_default
    stamp = Time.now.to_i.to_s
    assert PingRoom::Webhook.verify_signature(payload: RAW_BODY, secret: SECRET, timestamp: stamp, signature: v1(RAW_BODY, stamp))
  end

  def test_a_payload_that_is_not_a_string_raises_type_error_not_false
    [{}, nil, [], 42, true, JSON.parse(RAW_BODY), :sym, StringIO.new(RAW_BODY)].each do |payload|
      error = assert_raises(TypeError) { verify(payload: payload, signature_v2: v2, delivery_id: DELIVERY, require_v2: true) }
      assert_match(/raw request body/, error.message)
      assert_match(/request\.body\.read/, error.message)
    end
    assert_raises(TypeError) { PingRoom::Webhook.verify_signature(payload: {}, signature: 'nope', timestamp: 'nope', secret: SECRET) }
  end

  def test_the_comparison_goes_through_openssls_constant_time_compare
    called = []
    trace = TracePoint.new(:c_call) { |point| called << point.method_id if point.method_id == :fixed_length_secure_compare }
    trace.enable { assert verify(signature: v1) }
    assert_equal [:fixed_length_secure_compare], called
    trace.enable { refute verify(signature: "#{v1[0, 63]}0") }
    assert_equal 2, called.size, 'a mismatch of the right length is compared the same way'
  end

  def test_header_names
    assert_equal 'X-PingRoom-Signature', PingRoom::Webhook::SIGNATURE_HEADER
    assert_equal 'X-PingRoom-Signature-V2', PingRoom::Webhook::SIGNATURE_V2_HEADER
    assert_equal 'X-PingRoom-Timestamp', PingRoom::Webhook::TIMESTAMP_HEADER
    assert_equal 'X-PingRoom-Delivery', PingRoom::Webhook::DELIVERY_HEADER
    assert_equal 'X-PingRoom-Event', PingRoom::Webhook::EVENT_HEADER
  end

  # ---- send_incoming -----------------------------------------------------

  def test_send_incoming_posts_json_and_returns_the_result
    transport = FakeTransport.new(status: 201, body: { 'success' => true, 'notification_id' => 'n9' })
    result = PingRoom::Webhook.send_incoming(
      HOOK, { message: 'hi', action: 2, data: { a: 1 }, requires_ack: true, ack_timeout_seconds: 120 },
      transport: transport, idempotency_key: 'k1'
    )
    assert_equal 'n9', result['notification_id']
    request = transport.last
    assert_equal 'POST', request.http_method
    assert_equal HOOK, request.url
    assert_equal 'k1', request.headers['Idempotency-Key']
    assert_equal 'application/json', request.headers['Content-Type']
    assert_equal 'application/json', request.headers['Accept']
    assert_equal "pingroom-ruby/#{PingRoom::VERSION}", request.headers['User-Agent']
    refute request.headers.key?('Authorization')
    assert_equal({ 'message' => 'hi', 'action' => 2, 'data' => { 'a' => 1 }, 'requires_ack' => true,
                   'ack_timeout_seconds' => 120 }, json_body(request))
    assert_equal 30, request.timeout
  end

  def test_send_incoming_preserves_an_explicit_null_action
    transport = FakeTransport.new(status: 200, body: { 'success' => true, 'action' => nil })
    PingRoom::Webhook.send_incoming(HOOK, { title: 'Deployment', message: 'Version 2 is live', action: nil }, transport: transport)
    assert_equal({ 'title' => 'Deployment', 'message' => 'Version 2 is live', 'action' => nil }, json_body(transport.last))
  end

  def test_the_field_list_is_the_servers_in_order
    assert_equal %w[title message action emoji icon color sound data correlation_id reply_to tags is_urgent
                    requires_ack ack_mode ack_timeout_seconds live_status metric],
                 PingRoom::Webhook::INCOMING_WEBHOOK_FIELDS
  end

  def test_send_incoming_forwards_every_field_the_server_accepts
    payload = {
      title: 'Build 512', message: 'green', action: 3, emoji: '🚀', icon: 'rocket', color: '#e33122', sound: 'ting',
      data: { commit: 'abc123' }, correlation_id: 'c-1', reply_to: 'r-1', tags: %w[deploy prod], is_urgent: true,
      requires_ack: true, ack_mode: 'all', ack_timeout_seconds: 300, live_status: { state: 'running', template: 'status' },
      replace_key: 'build-512'
    }
    metric_payload = payload.merge(metric: { key: 'mrr', value: 12_400, label: 'MRR', format: 'currency', unit: 'USD' })
    metric_payload.delete(:live_status)
    covered = (payload.keys + metric_payload.keys).uniq.map(&:to_s).sort
    assert_equal (PingRoom::Webhook::INCOMING_WEBHOOK_FIELDS + ['replace_key']).sort, covered,
                 'every documented field is exercised, or a dropped one slips past'
    [payload, metric_payload].each do |body|
      transport = FakeTransport.new(status: 200, body: { 'success' => true })
      PingRoom::Webhook.send_incoming(HOOK, body, transport: transport)
      assert_equal JSON.parse(JSON.generate(body)), json_body(transport.last)
    end
  end

  def test_the_body_key_order_is_the_servers_field_order_with_replace_key_last
    transport = FakeTransport.new(status: 200, body: { 'success' => true })
    PingRoom::Webhook.send_incoming(HOOK, { replace_key: 'k', tags: ['a'], message: 'm', title: 't' }, transport: transport)
    assert_equal %w[title message tags replace_key], json_body(transport.last).keys
  end

  def test_an_unknown_field_is_refused_not_dropped
    transport = FakeTransport.new(status: 200, body: { 'success' => true })
    error = assert_error('invalid_request') { PingRoom::Webhook.send_incoming(HOOK, { mesage: 'typo' }, transport: transport) }
    assert_match(/Unknown webhook field\(s\): mesage/, error.message)
    assert_empty transport.requests
  end

  def test_buttons_tags_and_replace_key_are_checked_like_a_broadcast
    transport = FakeTransport.new(status: 200, body: { 'success' => true })
    button = PingRoom::PingAction.webhook('Clean up now', 'https://ops.example.com/cleanup', id: 'clean', style: 'danger',
                                                                                             body: { host: 'db-2' })
    PingRoom::Webhook.send_incoming(HOOK, { message: 'Disk 91%', data: { actions: [button] } }, transport: transport)
    assert_equal [button], json_body(transport.last)['data']['actions']
    assert_error('invalid_data') do
      PingRoom::Webhook.send_incoming(HOOK, { message: 'x', data: { actions: [{ label: 'x', type: 'open_url', url: 'http://a.example.com' }] } },
                                      transport: transport)
    end
    assert_error('invalid_request') { PingRoom::Webhook.send_incoming(HOOK, { message: 'x', tags: ['-x'] }, transport: transport) }
    assert_error('invalid_request') { PingRoom::Webhook.send_incoming(HOOK, { message: 'x', replace_key: 'has space' }, transport: transport) }
    assert_error('invalid_request') { PingRoom::Webhook.send_incoming(HOOK, { message: 'x', replace_key: nil }, transport: transport) }
    assert_equal 1, transport.requests.size
  end

  def test_a_live_stream_body_refuses_buttons
    transport = FakeTransport.new(status: 200, body: { 'success' => true })
    error = assert_error('invalid_data') do
      PingRoom::Webhook.send_incoming(
        HOOK, { correlation_id: 'c', live_status: { state: 'running' }, data: { actions: [{ label: 'x' }] } }, transport: transport
      )
    end
    assert_match(/A live-progress stream cannot carry buttons/, error.message)
  end

  def test_a_live_status_builder_body_is_a_valid_webhook_payload
    transport = FakeTransport.new(status: 200, body: { 'success' => true })
    PingRoom::Webhook.send_incoming(HOOK, PingRoom::LiveStatus.progress('deploy-42', state: 'running', progress: 0.4),
                                    transport: transport)
    assert_equal({ 'correlation_id' => 'deploy-42', 'live_status' => { 'template' => 'progress', 'state' => 'running', 'progress' => 0.4 } },
                 json_body(transport.last))
  end

  def test_public_ceiling_text_limits_and_the_action_slot
    transport = FakeTransport.new(status: 201, body: { 'success' => true })
    PingRoom::Webhook.send_incoming(HOOK, { message: 'm' * 160, title: 't' * 40 }, transport: transport)
    assert_equal({ 'title' => 't' * 40, 'message' => 'm' * 160 }, json_body(transport.last))
    error = assert_error('invalid_request') { PingRoom::Webhook.send_incoming(HOOK, { message: 'm' * 161 }, transport: transport) }
    assert_match(/message.*160.*161/, error.message)
    error = assert_error('invalid_request') { PingRoom::Webhook.send_incoming(HOOK, { message: 'ok', title: 't' * 41 }, transport: transport) }
    assert_match(/title.*40.*41/, error.message)
    assert_error('invalid_request') { PingRoom::Webhook.send_incoming(HOOK, { action: 17 }, transport: transport) }
    assert_error('invalid_data') { PingRoom::Webhook.send_incoming(HOOK, { data: [1] }, transport: transport) }
    assert_equal 1, transport.requests.size
  end

  def test_the_idempotency_key_rules_of_a_webhook
    transport = FakeTransport.new(status: 200, body: { 'success' => true })
    ['deploy-✅', 'k' * 256, '   '].each do |key|
      error = assert_error('invalid_request') { PingRoom::Webhook.send_incoming(HOOK, { message: 'hi' }, transport: transport, idempotency_key: key) }
      assert_match(/idempotency_key/, error.message)
    end
    assert_empty transport.requests
    PingRoom::Webhook.send_incoming(HOOK, { message: 'hi' }, transport: transport, idempotency_key: 'build 42')
    PingRoom::Webhook.send_incoming(HOOK, { message: 'hi' }, transport: transport, idempotency_key: '')
    PingRoom::Webhook.send_incoming(HOOK, { message: 'hi' }, transport: transport)
    assert_equal ['build 42', nil, nil], transport.requests.map { |r| r.headers['Idempotency-Key'] }
  end

  def test_send_incoming_refuses_an_insecure_url_and_never_echoes_a_bad_one
    transport = FakeTransport.new(status: 200, body: { 'success' => true })
    assert_error('insecure_url') { PingRoom::Webhook.send_incoming('http://evil.example.com/x', { message: 'x' }, transport: transport) }
    error = assert_error('invalid_url') { PingRoom::Webhook.send_incoming('not-a-url/secret-SYNTHETIC', { message: 'hi' }, transport: transport) }
    refute_includes error.message, 'secret-SYNTHETIC'
    assert_error('invalid_url') { PingRoom::Webhook.send_incoming('https://user:pw@api.pingroom.io/x', { message: 'x' }, transport: transport) }
    assert_empty transport.requests
    PingRoom::Webhook.send_incoming('http://localhost:3000/hook', { message: 'x' }, transport: transport)
    PingRoom::Webhook.send_incoming('http://internal.test/hook', { message: 'x' }, transport: transport, allow_insecure: true)
    assert_equal 2, transport.requests.size
  end

  def test_a_failure_body_is_a_ping_room_error_with_retry_after
    transport = FakeTransport.new(status: 429, body: { 'success' => false, 'error' => 'cooldown_active', 'message' => 'wait', 'retry_after' => 5 })
    error = assert_error('cooldown_active', status: 429) { PingRoom::Webhook.send_incoming(HOOK, { message: 'hi' }, transport: transport) }
    assert_equal 5, error.retry_after
  end

  def test_a_2xx_that_says_success_false_maps_to_the_server_error
    transport = FakeTransport.new(status: 200, body: { 'success' => false, 'error' => 'webhook_disabled', 'message' => 'Webhook is currently disabled' })
    assert_error('webhook_disabled', status: 200) { PingRoom::Webhook.send_incoming(HOOK, { message: 'hi' }, transport: transport) }
  end

  def test_a_2xx_that_is_not_success_true_is_invalid_response
    url = 'https://api.pingroom.io/api/webhooks/AB12/secret-SYNTHETIC'
    [['an HTML page', '<html>Please sign in to the hotspot</html>', 200], ['plain text', 'OK', 200], ['an empty body', '', 200],
     ['an empty 204', '', 204], ['a JSON null', 'null', 200], ['an array', '[]', 200],
     ['an object without success', '{"notification_id":"n1"}', 200], ['a non-boolean success', '{"success":"true"}', 200]]
      .each do |label, body, status|
      transport = FakeTransport.new(status: status, body: body)
      error = assert_error('invalid_response', status: 0) { PingRoom::Webhook.send_incoming(url, { message: 'hi' }, transport: transport) }
      refute_includes error.message, 'secret-SYNTHETIC', label
    end
  end

  def test_every_success_shape_the_server_sends_comes_back_whole
    bodies = [
      { 'success' => true, 'message' => 'Webhook triggered successfully', 'notification_id' => 'n1', 'room' => { 'id' => 'r1' },
        'webhook' => { 'id' => 'w1' }, 'action' => nil, 'action_state' => nil, 'triggered_at' => '2026-11-07T10:00:00+00:00' },
      { 'success' => true, 'notification_id' => 'n2', 'correlation_id' => 'deploy-1', 'live_status' => { 'state' => 'running' },
        'idempotent' => true },
      { 'success' => true, 'notification_id' => 'n3', 'replaced' => true, 'actions' => [{ 'id' => 'a1' }],
        'action_signing_secret' => 'sek' }
    ]
    bodies.each do |body|
      [200, 201].each do |status|
        assert_equal body, PingRoom::Webhook.send_incoming(HOOK, { message: 'hi' }, transport: FakeTransport.new(status: status, body: body))
      end
    end
  end

  def test_a_wrapped_transport_error_never_carries_the_webhook_url
    url = 'https://example.invalid/webhooks/secret-SYNTHETIC?x=1'
    failing = FakeTransport.new do |request, _n|
      raise IOError, "request to #{request.url} failed, reason: getaddrinfo ENOTFOUND (path /webhooks/secret-SYNTHETIC)"
    end
    error = assert_error('network_error') { PingRoom::Webhook.send_incoming(url, { message: 'hi' }, transport: failing) }
    assert_instance_of PingRoom::NetworkError, error
    refute_includes error.message, 'secret-SYNTHETIC'
    assert_match(%r{https://example\.invalid/\[redacted\]}, error.message)
    assert_match(/ENOTFOUND/, error.message)
  end

  def test_a_redirect_is_refused
    [307, 308].each do |status|
      transport = FakeTransport.new(status: status, headers: { 'Location' => 'https://elsewhere.invalid/collect' })
      assert_error('redirect_refused', status: status) { PingRoom::Webhook.send_incoming(HOOK, { message: 'private' }, transport: transport) }
      assert_equal 1, transport.requests.size
    end
  end

  def test_a_timeout_passes_through_and_the_timeout_option_reaches_the_transport
    transport = FakeTransport.new { raise PingRoom::TimeoutError }
    assert_error('timeout') { PingRoom::Webhook.send_incoming(HOOK, { message: 'hi' }, transport: transport, timeout: 7) }
    assert_equal 7, transport.last.timeout
    assert_raises(ArgumentError) { PingRoom::Webhook.send_incoming(HOOK, { message: 'hi' }, transport: transport, timeout: 0) }
  end
end
