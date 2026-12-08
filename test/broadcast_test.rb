# frozen_string_literal: true

require_relative 'test_helper'

# Expectations come from sdk/test/broadcast.test.mjs, client-hardening.test.mjs,
# replace.test.mjs, tags.test.mjs and attachments.test.mjs.
class BroadcastTest < Minitest::Test
  PING = { 'id' => 'n1', 'message' => 'hi', 'created_at' => 'now', 'action_number' => nil, 'action_icon' => nil,
           'trigger_source' => nil }.freeze

  def test_posts_the_ping_body_to_the_right_path
    client, transport = client(status: 201, body: PING)
    result = client.broadcast('ab12', message: 'hi', data: { commit: 'abc' }, correlation_id: 'c1',
                                      requires_ack: true, ack_timeout_seconds: 300)
    assert_equal 'n1', result['id']
    request = transport.last
    assert_equal 'POST', request.http_method
    assert_equal 'https://api.pingroom.io/api/agent/rooms/ab12/notifications', request.url
    assert_equal 'application/json', request.headers['Content-Type']
    assert_equal({ 'message' => 'hi', 'data' => { 'commit' => 'abc' }, 'correlation_id' => 'c1',
                   'requires_ack' => true, 'ack_timeout_seconds' => 300 }, json_body(request))
    refute request.headers.key?('Idempotency-Key')
  end

  def test_every_field_is_sent_under_its_wire_name
    client, transport = client(status: 201, body: PING)
    client.broadcast(
      'AB12', message: 'Deploy', title: 'Ship', action_number: 3, action_icon: 'rocket', data: { v: 1 },
              correlation_id: 'c-1', reply_to: 'r-1', tags: %w[deploy prod], replace_key: 'build-41',
              attachment_ids: %w[a1 a2], requires_ack: true, ack_mode: 'all', is_urgent: true,
              ack_timeout_seconds: 600, idempotency_key: 'deploy-1'
    )
    assert_equal(
      { 'message' => 'Deploy', 'title' => 'Ship', 'action_number' => 3, 'action_icon' => 'rocket',
        'data' => { 'v' => 1 }, 'correlation_id' => 'c-1', 'reply_to' => 'r-1', 'tags' => %w[deploy prod],
        'attachment_ids' => %w[a1 a2], 'requires_ack' => true, 'ack_mode' => 'all', 'is_urgent' => true,
        'ack_timeout_seconds' => 600, 'replace_key' => 'build-41' },
      json_body(transport.last)
    )
    assert_equal 'deploy-1', transport.last.headers['Idempotency-Key']
    refute_includes transport.last.body, 'idempotency'
  end

  def test_a_field_left_out_is_not_sent_and_nil_is_sent_as_null
    client, transport = client(status: 201, body: PING)
    client.broadcast('AB12', message: 'hi')
    assert_equal({ 'message' => 'hi' }, json_body(transport.last))

    client.broadcast('AB12', message: 'hi', title: nil, data: nil, tags: nil, action_number: nil, ack_timeout_seconds: nil)
    assert_equal({ 'message' => 'hi', 'title' => nil, 'data' => nil, 'tags' => nil, 'action_number' => nil,
                   'ack_timeout_seconds' => nil }, json_body(transport.last))
    assert_includes transport.last.body, '"title":null'
  end

  def test_a_null_replace_key_is_refused_as_the_typescript_sdk_does
    client, transport = client(status: 201, body: PING)
    assert_error('invalid_request') { client.broadcast('AB12', message: 'hi', replace_key: nil) }
    assert_empty transport.requests
  end

  def test_is_urgent_does_not_imply_requires_ack
    client, transport = client(status: 201, body: PING)
    client.broadcast('ab12', message: 'prod is down', is_urgent: true)
    assert_equal({ 'message' => 'prod is down', 'is_urgent' => true }, json_body(transport.last))
  end

  def test_public_room_text_boundaries_are_accepted_and_the_ceiling_is_enforced
    client, transport = client(status: 201, body: PING)
    client.broadcast('public1', message: 'm' * 160, title: 't' * 40)
    assert_equal({ 'message' => 'm' * 160, 'title' => 't' * 40 }, json_body(transport.last))
    client.broadcast('public1', message: '😀' * 160)
    error = assert_error('invalid_request') { client.broadcast('ab12', message: 'm' * 161) }
    assert_match(/message.*160.*161/, error.message)
    error = assert_error('invalid_request') { client.broadcast('ab12', message: 'ok', title: 't' * 41) }
    assert_match(/title.*40.*41/, error.message)
    assert_equal 2, transport.requests.size
  end

  def test_a_value_is_counted_after_the_servers_trim_and_sent_as_given
    client, transport = client(status: 201, body: PING)
    # Laravel's TrimStrings strips Unicode whitespace and invisible characters
    # before it counts; counted raw, these were refused here and accepted there.
    message = " \u00a0#{'m' * 160}\u200b\n"
    title = "\t#{'t' * 40}\u3000"
    client.broadcast('public1', message: message, title: title)
    assert_equal({ 'message' => message, 'title' => title }, json_body(transport.last))
    # What PCRE's \s does not strip still counts.
    assert_raises(PingRoom::Error) { client.broadcast('ab12', message: "\x1c#{'m' * 160}") }
    error = assert_raises(PingRoom::Error) { client.broadcast('ab12', message: " #{'m' * 161} ") }
    assert_match(/message.*160.*161/, error.message)
    assert_equal 1, transport.requests.length
  end

  def test_message_is_required_and_must_be_text
    client, transport = client(status: 201, body: PING)
    [nil, '', '   ', " \n", 42].each do |message|
      assert_error('invalid_request') { client.broadcast('ab12', message: message) }
    end
    assert_empty transport.requests
  end

  def test_action_number_is_one_to_sixteen
    client, transport = client(status: 201, body: PING)
    [0, 17, 1.5, '2', true].each { |n| assert_error('invalid_request') { client.broadcast('ab12', message: 'x', action_number: n) } }
    client.broadcast('ab12', message: 'x', action_number: 16)
    client.broadcast('ab12', message: 'x', action_number: 2.0)
    assert_equal 16, json_body(transport.requests[0])['action_number']
    assert_equal 2, json_body(transport.requests[1])['action_number']
    refute_includes transport.requests[1].body, '2.0'
  end

  def test_data_is_measured_the_way_the_server_measures_it
    client, transport = client(status: 201, body: PING)
    # 2,000 Persian characters are 4 KB of UTF-8 but 12 KB of json_encode output.
    assert_error('invalid_data') { client.broadcast('ab12', message: 'hi', data: { note: 'س' * 2000 }) }
    # json_encode escapes every slash, so 4,100 of them pass 8 KB too.
    assert_error('invalid_data') { client.broadcast('ab12', message: 'hi', data: { path: '/' * 4100 }) }
    assert_empty transport.requests
    client.broadcast('ab12', message: 'hi', data: { note: 'a' * 8000 })
    assert_equal 1, transport.requests.size
  end

  def test_data_must_be_an_object_with_at_most_25_keys
    client, = client(status: 201, body: PING)
    assert_error('invalid_data') { client.broadcast('ab12', message: 'hi', data: [1]) }
    assert_error('invalid_data') { client.broadcast('ab12', message: 'hi', data: 'x') }
    assert_error('invalid_data') { client.broadcast('ab12', message: 'hi', data: (1..26).to_h { |i| ["k#{i}", i] }) }
    assert client.broadcast('ab12', message: 'hi', data: (1..25).to_h { |i| ["k#{i}", i] })
    assert_error('invalid_data') { client.broadcast('ab12', message: 'hi', data: { 'a' => Float::NAN }) }
    assert_error('invalid_data') { client.broadcast('ab12', message: 'hi', data: { 'a' => "\xFF".dup.force_encoding('UTF-8') }) }
  end

  def test_symbol_and_string_keys_are_one_shape_and_a_clash_is_refused
    client, transport = client(status: 201, body: PING)
    client.broadcast('ab12', message: 'hi', data: { a: { b: [{ c: 1 }] }, 'd' => :e })
    assert_equal({ 'a' => { 'b' => [{ 'c' => 1 }] }, 'd' => 'e' }, json_body(transport.last)['data'])
    assert_error('invalid_data') { client.broadcast('ab12', message: 'hi', data: { a: 1, 'a' => 2 }) }
  end

  def test_a_binary_string_that_is_utf8_is_sent_as_utf8
    client, transport = client(status: 201, body: PING)
    client.broadcast('ab12', message: 'héllo'.b, data: { 'note' => 'é'.b })
    assert_equal 'héllo', json_body(transport.last)['message']
    assert_equal 'é', json_body(transport.last)['data']['note']
    assert_error('invalid_request') { client.broadcast('ab12', message: "\xFF\xFE".b) }
  end

  def test_tags_are_checked_like_the_server_and_sent_as_given
    client, transport = client(status: 201, body: PING)
    client.broadcast('ab12', message: 'x', tags: ['Deploy ', 'deploy', 'prod_1', '  '])
    assert_equal ['Deploy ', 'deploy', 'prod_1', '  '], json_body(transport.last)['tags']
    client.broadcast('ab12', message: 'x', tags: [])
    ['-bad', 'has space', 'x' * 33, 'é', 'a/b'].each do |tag|
      error = assert_error('invalid_request') { client.broadcast('ab12', message: 'x', tags: [tag]) }
      assert_match(/not a valid tag/, error.message)
    end
    assert_error('invalid_request') { client.broadcast('ab12', message: 'x', tags: (1..11).map { |i| "t#{i}" }) }
    assert client.broadcast('ab12', message: 'x', tags: (1..10).map { |i| "t#{i}" })
    assert_error('invalid_request') { client.broadcast('ab12', message: 'x', tags: 'deploy') }
    assert_error('invalid_request') { client.broadcast('ab12', message: 'x', tags: ['ok', 1]) }
    # Eleven entries that normalize to ten are fine.
    assert client.broadcast('ab12', message: 'x', tags: ['A'] + ['a'] + (2..10).map { |i| "t#{i}" })
  end

  def test_replace_key_is_checked_and_sent_as_replace_key
    client, transport = client(status: 201, body: PING)
    client.broadcast('ab12', message: 'x', replace_key: 'build-41')
    assert_equal 'build-41', json_body(transport.last)['replace_key']
    client.broadcast('ab12', message: 'x', replace_key: 'a.b_c:d-e' + ('f' * 55))
    ['', 'has space', 'é', 'x' * 65, 'a/b', "a\n"].each do |key|
      assert_error('invalid_request') { client.broadcast('ab12', message: 'x', replace_key: key) }
    end
    refute_includes transport.requests.last.body.to_s.sub('replace_key', ''), 'replaceKey'
  end

  def test_buttons_are_checked_before_sending
    client, transport = client(status: 201, body: PING)
    button = PingRoom::PingAction.open_url('Open dashboard', 'https://grafana.example.com/d/disk')
    client.broadcast('ab12', message: 'Disk 91%', data: { actions: [button] })
    assert_equal [button], json_body(transport.last)['data']['actions']
    error = assert_error('invalid_data') do
      client.broadcast('ab12', message: 'x', data: { actions: [{ label: 'Go', type: 'open_url', url: 'http://x.example.com' }] })
    end
    assert_match(%r{data\.actions\.0\.url: A button url must start with https://}, error.message)
    assert_equal 1, transport.requests.size
  end

  def test_idempotency_key_is_a_header_never_a_body_field
    client, transport = client(status: 201, body: { 'id' => 'x' })
    client.broadcast('AB12', message: 'Deploy shipped', idempotency_key: 'deploy-1.4.0')
    client.broadcast('AB12', message: 'Deploy shipped')
    assert_equal 'deploy-1.4.0', transport.requests[0].headers['Idempotency-Key']
    assert_equal({ 'message' => 'Deploy shipped' }, json_body(transport.requests[0]))
    refute transport.requests[1].headers.key?('Idempotency-Key')
  end

  def test_idempotency_key_rules
    client, transport = client(status: 201, body: { 'id' => 'x' })
    ['', '   ', 'k' * 256, 'deploy-✅', 'ключ', 'café', "line\nbreak", "tab\there", "nul\u0000inside", "del\u007f", 42, nil]
      .each do |key|
      error = assert_error('invalid_request') { client.broadcast('AB12', message: 'x', idempotency_key: key) }
      assert_match(/idempotency_key/, error.message, key.inspect)
    end
    assert_empty transport.requests
    client.broadcast('AB12', message: 'x', idempotency_key: 'deploy 1.4.0 abc123')
    client.broadcast('AB12', message: 'x', idempotency_key: " \t deploy-2\n")
    client.broadcast('AB12', message: 'x', idempotency_key: " #{'k' * 255} ")
    printable = (0x21..0x7E).map(&:chr).join
    client.broadcast('AB12', message: 'x', idempotency_key: "a #{printable}")
    assert_equal ['deploy 1.4.0 abc123', 'deploy-2', 'k' * 255, "a #{printable}"],
                 transport.requests.map { |r| r.headers['Idempotency-Key'] }
  end

  def test_room_code_is_path_encoded_and_must_not_be_empty
    client, transport = client(status: 201, body: PING)
    client.broadcast('ab 12/x', message: 'hi')
    assert_equal '/api/agent/rooms/ab%2012%2Fx/notifications', path_of(transport.last)
    ['', '.', '..'].each { |code| assert_error('invalid_request') { client.broadcast(code, message: 'hi') } }
  end

  def test_a_link_ping_and_a_location_ping_ride_in_data
    client, transport = client(status: 201, body: PING)
    client.broadcast('ab12', message: 'Build 512 ready',
                             data: { commit: 'abc123' }.merge(PingRoom.link_ping(url: 'https://ci.example.com/b/512',
                                                                                 button_label: 'Open build')))
    assert_equal({ 'commit' => 'abc123', 'url' => 'https://ci.example.com/b/512', 'button_label' => 'Open build' },
                 json_body(transport.last)['data'])
    client.broadcast('ab12', message: 'Meet me here',
                             data: PingRoom.location_ping(latitude: 25.2048, longitude: 55.2708, label: 'Dubai Mall'))
    assert_equal({ 'location' => { 'latitude' => 25.2048, 'longitude' => 55.2708, 'label' => 'Dubai Mall' } },
                 json_body(transport.last)['data'])
  end

  def test_up_to_four_attachment_ids_ride_the_body
    client, transport = client(status: 201, body: PING)
    client.broadcast('AB12', message: 'report attached', attachment_ids: %w[att_1 att_2 att_3 att_4])
    assert_equal %w[att_1 att_2 att_3 att_4], json_body(transport.last)['attachment_ids']
  end

  def test_an_error_response_is_raised_with_its_code
    client, = client(status: 403, body: { 'code' => 'pings_closed', 'message' => 'closed' })
    error = assert_error('pings_closed', status: 403) { client.broadcast('AB12', message: 'hi') }
    refute_includes error.message, TOKEN
  end

  def test_a_replayed_result_and_unknown_fields_come_back_untouched
    body = PING.merge('replaced' => true, 'action_signing_secret' => 's', 'future_field' => [1])
    client, = client(status: 200, body: body)
    assert_equal body, client.broadcast('AB12', message: 'hi')
  end

  def test_broadcast_does_not_retry_by_itself
    client, transport = client(PingRoom::TimeoutError.new)
    assert_error('timeout') { client.broadcast('AB12', message: 'hi', idempotency_key: 'k') }
    assert_equal 1, transport.requests.size
  end
end
