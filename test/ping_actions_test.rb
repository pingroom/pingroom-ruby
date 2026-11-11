# frozen_string_literal: true

require_relative 'test_helper'

# Expectations come from sdk/test/ping-actions.test.mjs.
class PingActionsTest < Minitest::Test
  OPEN = { 'label' => 'Open dashboard', 'type' => 'open_url', 'url' => 'https://grafana.example.com/d/disk' }.freeze
  HOOK = { 'id' => 'clean', 'label' => 'Clean up now', 'type' => 'webhook', 'url' => 'https://ops.example.com/cleanup',
           'body' => { 'host' => 'db-2' }, 'style' => 'danger' }.freeze
  ACTION = PingRoom::PingAction

  def refused(pattern, &)
    error = assert_error('invalid_data', &)
    assert_match pattern, error.message
  end

  def test_the_builders_make_the_wire_objects_data_actions_takes
    assert_equal OPEN, ACTION.open_url('Open dashboard', 'https://grafana.example.com/d/disk')
    assert_equal HOOK.slice('label', 'type', 'url', 'id', 'style', 'body'),
                 ACTION.webhook('Clean up now', 'https://ops.example.com/cleanup', id: 'clean', style: 'danger', body: { host: 'db-2' })
    assert_equal %w[label type url id style body],
                 ACTION.webhook('Clean up now', 'https://ops.example.com/cleanup', id: 'clean', style: 'danger', body: { host: 'db-2' }).keys
    # The label every recipient sees: NFC, spaces collapsed, trimmed.
    assert_equal 'Open it', ACTION.open_url('  Open  it ', 'https://example.com/')['label']
    assert_equal 'café ok', ACTION.open_url('café   ok', 'https://example.com/')['label']
  end

  def test_the_builders_refuse_what_the_server_would_refuse_before_any_request
    refused(/web address, domain name or IP/) { ACTION.open_url('paypal.com', 'https://evil.example.com/') }
    refused(/PingRoom's own buttons/) { ACTION.open_url('👍 Pong Back', 'https://example.com/') }
    refused(/invisible formatting/) { ACTION.open_url('Pay ‮lapyap', 'https://example.com/') }
    refused(%r{https://}) { ACTION.open_url('Go', 'http://example.com/') }
    refused(/plain hostname/) { ACTION.open_url('Go', 'https://paypal.com@evil.example.com/') }
    refused(/punycode/) { ACTION.open_url('Go', 'https://pаypal.com/') }
    refused(/public hostname/) { ACTION.open_url('Go', 'https://127.0.0.1/') }
    refused(/cannot name a port/) { ACTION.webhook('Run', 'https://ops.example.com:8443/') }
    refused(/public hostname/) { ACTION.webhook('Run', 'https://db.internal/') }
    refused(/JSON object/) { ACTION.webhook('Run', 'https://ops.example.com/', body: ['x']) }
    refused(/1024 bytes/) { ACTION.webhook('Run', 'https://ops.example.com/', body: { x: 'é' * 200 }) }
    refused(/button id/) { ACTION.open_url('Go', 'https://example.com/', id: 'Bad Id') }
    refused(/style/) { ACTION.open_url('Go', 'https://example.com/', style: 'red') }
    refused(/only a webhook button takes a body/) { ACTION.open_url('Go', 'https://example.com/', body: { x: 1 }) }
    refused(/at most 10 keys|takes at most 10 keys/) { ACTION.webhook('Run', 'https://ops.example.com/', body: (1..11).to_h { |i| ["k#{i}", i] }) }
  end

  def test_a_label_may_be_a_zwj_emoji_sequence_but_not_invisible_text
    assert_equal '👨‍👩‍👧 Family', ACTION.open_url('👨‍👩‍👧 Family', 'https://example.com/')['label']
    refused(/invisible formatting/) { ACTION.open_url('Pong​ Back', 'https://example.com/') }
    refused(/at most 26 characters/) { ACTION.open_url('a' * 27, 'https://example.com/') }
    refused(/needs a label/) { ACTION.open_url('   ', 'https://example.com/') }
    refused(/valid UTF-8/) { ACTION.open_url("\xFF".dup.force_encoding('UTF-8'), 'https://example.com/') }
    assert_equal 'A button needs a label.', PingRoom::PingActions.clean_label("\xFF".dup.force_encoding('UTF-8')).error
    refused(/needs a url/) { ACTION.open_url('Go', '') }
  end

  def test_broadcast_sends_buttons_in_data_actions_and_returns_the_signing_secret
    response = { 'id' => 'n1', 'message' => 'Disk 91%', 'created_at' => 'now',
                 'actions' => [OPEN.merge('id' => 'a1', 'style' => 'default', 'host' => 'grafana.example.com'),
                               { 'id' => 'clean', 'label' => 'Clean up now', 'type' => 'webhook', 'style' => 'danger' }],
                 'actions_expire_at' => '2026-11-12T10:00:00+00:00', 'action_runs' => [], 'action_signing_secret' => 'ab' * 32 }
    client, transport = client(status: 201, body: response)
    result = client.broadcast('AB12', message: 'Disk 91%',
                                      data: { actions: [ACTION.open_url(OPEN['label'], OPEN['url']),
                                                        ACTION.webhook(HOOK['label'], HOOK['url'], id: 'clean', style: 'danger', body: { host: 'db-2' })] })
    assert_equal 1, transport.requests.size
    assert_equal [OPEN, HOOK], json_body(transport.last)['data']['actions']
    assert_equal 'ab' * 32, result['action_signing_secret']
    assert_nil result['actions'][1]['url']
  end

  def test_broadcast_refuses_invalid_raw_actions_naming_every_field
    client, transport = client(status: 201, body: { 'id' => 'n1' })
    refused(/data\.actions\.0\.label: .*data\.actions\.0\.url:/) do
      client.broadcast('AB12', message: 'x', data: { actions: [{ label: 'paypal.com', type: 'open_url', url: 'http://x' }] })
    end
    refused(/1 to 3 buttons/) { client.broadcast('AB12', message: 'x', data: { actions: [OPEN, OPEN, OPEN, OPEN] }) }
    refused(/1 to 3 buttons/) { client.broadcast('AB12', message: 'x', data: { actions: [] }) }
    refused(/data\.actions\.1\.id: Each button on a Ping needs its own id/) do
      client.broadcast('AB12', message: 'x', data: { actions: [OPEN.merge('id' => 'x'), OPEN.merge('id' => 'x')] })
    end
    refused(/Unknown button field: method/) { client.broadcast('AB12', message: 'x', data: { actions: [OPEN.merge('method' => 'POST')] }) }
    refused(/must be a list/) { client.broadcast('AB12', message: 'x', data: { actions: {} }) }
    refused(/Each button must be an object/) { client.broadcast('AB12', message: 'x', data: { actions: ['x'] }) }
    refused(/Each button must be an object/) { client.broadcast('AB12', message: 'x', data: { actions: [{ '0' => 'a' }] }) }
    refused(/Only a webhook button takes a body/) do
      client.broadcast('AB12', message: 'x', data: { actions: [OPEN.merge('body' => { 'a' => 1 })] })
    end
    assert_empty transport.requests
    # nil is absent, as on the server.
    client.broadcast('AB12', message: 'x', data: { actions: nil })
    assert_equal 1, transport.requests.size
  end

  def test_symbol_keyed_buttons_are_checked_and_sent
    client, transport = client(status: 201, body: { 'id' => 'n1' })
    client.broadcast('AB12', message: 'x', data: { actions: [{ label: 'Open', type: 'open_url', url: 'https://example.com/a' }] })
    assert_equal [{ 'label' => 'Open', 'type' => 'open_url', 'url' => 'https://example.com/a' }], json_body(transport.last)['data']['actions']
  end

  def test_the_doors_that_never_carry_buttons_refuse_data_actions_before_the_request
    client, transport = client(status: 201, body: { 'id' => 'q', 'state' => 'pending' })
    data = { actions: [OPEN] }
    {
      'A replacement' => -> { client.notifications.replace('AB12', 'n1', message: 'x', data: data) },
      'A Question' => -> { client.questions.ask('AB12', prompt: 'Ship?', data: data) },
      'An approval' => -> { client.approvals.request('AB12', question: 'Ship?', data: data) },
      'A handoff' => -> { client.handoffs.request_ack(prompt: 'Look', data: data) },
      'A handoff (ask)' => -> { client.handoffs.ask(prompt: 'Which?', options: %w[a b], data: data) },
      'A live-progress stream' => -> { client.live.push('AB12', correlation_id: 'c1', live_status: { state: 'running', message: 'x' }, data: data) }
    }.each do |where, send|
      error = assert_error('invalid_data', &send)
      assert_match(/\A#{Regexp.escape(where.sub(' (ask)', ''))} cannot carry buttons/, error.message)
    end
    assert_empty transport.requests
  end

  def test_incoming_webhooks_carry_buttons_on_an_ordinary_ping_and_refuse_them_on_a_stream
    url = 'https://api.example.test/api/webhooks/AB12/secret'
    transport = FakeTransport.new(status: 200, body: { 'success' => true, 'notification_id' => 'n1',
                                                       'actions' => [{ 'id' => 'clean' }], 'action_signing_secret' => 'cd' * 32 })
    result = PingRoom::Webhook.send_incoming(url, { message: 'Disk 91%', data: { actions: [HOOK] } }, transport: transport)
    assert_equal [HOOK], json_body(transport.last)['data']['actions']
    assert_equal 'cd' * 32, result['action_signing_secret']
    refused(/live-progress stream cannot carry buttons/) do
      PingRoom::Webhook.send_incoming(url, { data: { actions: [HOOK] }, live_status: { state: 'running' }, correlation_id: 'c' }, transport: transport)
    end
    refused(/public hostname/) do
      PingRoom::Webhook.send_incoming(url, { message: 'x', data: { actions: [HOOK.merge('url' => 'https://10.0.0.5/')] } }, transport: transport)
    end
    assert_equal 1, transport.requests.size
  end

  def test_a_button_delivery_verifies_with_the_pings_own_secret
    secret = '81a29861609a0f98edae7253d871a336aa20ef1df78d1dac0da521d983b54623'
    payload = JSON.generate('event' => 'notification.action', 'notification_id' => '9b2f5c1e-0000-4000-8000-000000000001',
                            'action_id' => 'clean', 'room' => { 'code' => 'AB12CD', 'name' => 'Ops' },
                            'actor' => { 'id' => '0123456789abcdef0123456789abcdef', 'display_name' => 'Sam' },
                            'correlation_id' => nil, 'body' => { 'host' => 'db-2' }, 'timestamp' => '2026-11-11T10:00:00+00:00')
    stamp = Time.now.to_i.to_s
    delivery = '6c5b1a2e-0000-4000-8000-00000000000a'
    sig = OpenSSL::HMAC.hexdigest('SHA256', secret, "v2\n#{stamp}\n#{delivery}\n#{payload}")
    base = { payload: payload, signature_v2: sig, timestamp: stamp, delivery_id: delivery, secret: secret, require_v2: true }
    assert PingRoom::Webhook.verify_signature(**base)
    refute PingRoom::Webhook.verify_signature(**base, secret: 'ff' * 32)
    refute PingRoom::Webhook.verify_signature(**base, payload: payload.sub('db-2', 'db-3'))
    refute PingRoom::Webhook.verify_signature(**base, timestamp: (stamp.to_i - 3600).to_s)
  end

  def test_every_button_refusal_surfaces_its_status_and_code
    refusals = [[422, 'ping_buttons_agents_only'], [422, 'ping_buttons_unsupported_room'], [422, 'ping_buttons_with_ack'],
                [403, 'ping_buttons_require_pro']]
    assert_equal refusals.map(&:last), PingRoom::PING_ACTION_ERROR_CODES
    refusals.each do |status, code|
      client, = client(status: status, body: { 'code' => code, 'message' => code })
      assert_error(code, status: status) { client.broadcast('AB12', message: 'x', data: { actions: [OPEN] }) }
    end
  end

  def test_the_button_error_codes_exist_on_the_server_when_laravel_is_checked_out
    path = File.expand_path('../../laravel/app/Support/PingActionRules.php', __dir__)
    skip 'laravel/ is not checked out beside this repo' unless File.exist?(path)

    source = File.read(path)
    PingRoom::PING_ACTION_ERROR_CODES.each { |code| assert_includes source, "'#{code}'" }
  end
end
