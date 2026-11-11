# frozen_string_literal: true

require_relative 'test_helper'

# Expectations come from sdk/test/live.test.mjs and liveStatus.test.mjs.
class LiveTest < Minitest::Test
  NOTIFICATION_ID = '0198f3c2-6f0e-7d3a-9a55-3b1c2d4e5f60'

  def receipt(overrides = {})
    { 'notification_id' => NOTIFICATION_ID, 'correlation_id' => 'milk-1', 'state' => 'running', 'idempotent' => false,
      'claim' => { 'status' => 'claimed', 'by' => { 'id' => 'u1', 'name' => 'Alex' }, 'at' => 1_794_146_700, 'late' => false } }
      .merge(overrides)
  end

  def expired_release(overrides = {})
    { 'notification_id' => NOTIFICATION_ID, 'correlation_id' => 'milk-1', 'state' => 'failed', 'idempotent' => false,
      'claim' => { 'status' => 'expired', 'by' => nil, 'at' => nil, 'late' => false, 'realerted_at' => 1_794_146_000,
                   'ended_by' => 'member-1' } }.merge(overrides)
  end

  # ---- push / get --------------------------------------------------------

  def test_push_posts_the_whole_body_to_the_live_route
    client, transport = client(status: 201, body: { 'notification_id' => 'n1', 'correlation_id' => 'deploy-42', 'state' => 'started', 'idempotent' => false })
    body = PingRoom::LiveStatus.progress('deploy-42', { state: 'running', message: 'Building image', progress: 0.4 },
                                         { title: 'Deploy', tags: ['deploy'], data: { v: 1 } })
    result = client.live.push('AB12CD', body)
    assert_equal 'started', result['state']
    request = transport.last
    assert_equal 'POST', request.http_method
    assert_equal '/api/agent/rooms/AB12CD/live', path_of(request)
    assert_equal({ 'correlation_id' => 'deploy-42',
                   'live_status' => { 'template' => 'progress', 'state' => 'running', 'message' => 'Building image', 'progress' => 0.4 },
                   'title' => 'Deploy', 'tags' => ['deploy'], 'data' => { 'v' => 1 } }, json_body(request))
    refute request.headers.key?('Idempotency-Key')
  end

  def test_push_accepts_symbol_keys_and_validates_before_sending
    client, transport = client(status: 201, body: { 'state' => 'started' })
    client.live.push('AB12CD', correlation_id: 'c1', live_status: { state: 'running' })
    assert_equal({ 'correlation_id' => 'c1', 'live_status' => { 'state' => 'running' } }, json_body(transport.last))
    assert_error('invalid_request') { client.live.push('', correlation_id: 'c1', live_status: {}) }
    assert_error('invalid_request') { client.live.push('AB12CD', live_status: {}) }
    assert_error('invalid_request') { client.live.push('AB12CD', correlation_id: ' ', live_status: {}) }
    assert_error('invalid_request') { client.live.push('AB12CD', 'nope') }
    assert_error('invalid_data') { client.live.push('AB12CD', correlation_id: 'c', live_status: {}, data: [1]) }
    error = assert_error('invalid_data') do
      client.live.push('AB12CD', correlation_id: 'c', live_status: {}, data: { actions: [{}] })
    end
    assert_match(/A live-progress stream cannot carry buttons/, error.message)
    assert_error('invalid_request') { client.live.push('AB12CD', correlation_id: 'c', live_status: {}, tags: ['-x']) }
    assert_equal 1, transport.requests.size
  end

  def test_get_reads_back_a_stream_and_returns_nil_only_for_stream_not_found
    snapshot = { 'notification_id' => 'n1', 'correlation_id' => 'c-1', 'state' => 'running', 'template' => 'timer',
                 'started_at' => 5, 'future_field' => true }
    client, transport = client(status: 200, body: snapshot)
    assert_equal snapshot, client.live.get('AB12CD', 'c/1')
    assert_equal '/api/agent/rooms/AB12CD/live/c%2F1', path_of(transport.last)

    client, = client(status: 404, body: { 'code' => 'stream_not_found', 'message' => 'No live stream' })
    assert_nil client.live.get('AB12CD', 'corr-1')

    client, = client(status: 404, body: { 'message' => 'Resource not found.' })
    assert_error(nil, status: 404) { client.live.get('NOPE99', 'corr-1') }
    client, = client(status: 403, body: { 'code' => 'room_not_granted', 'message' => 'not granted' })
    assert_error('room_not_granted', status: 403) { client.live.get('AB12CD', 'corr-1') }
    client, = client(status: 404, body: { 'code' => 'stream_not_found' }, headers: {})
    assert_nil client.live.get('AB12CD', 'corr-1')
  end

  # ---- claim -------------------------------------------------------------

  def test_claim_posts_the_action_and_returns_the_receipt
    client, transport = client(status: 200, body: receipt)
    result = client.live.claim('AB12CD', NOTIFICATION_ID, 'claim')
    assert_equal receipt, result
    request = transport.last
    assert_equal 'POST', request.http_method
    assert_equal "/api/agent/rooms/AB12CD/live/#{NOTIFICATION_ID}/claim", path_of(request)
    assert_equal({ 'action' => 'claim' }, json_body(request))
  end

  def test_claim_accepts_each_transition_and_an_idempotent_replay_and_keeps_additive_fields
    [%w[claim claimed running], %w[release open running], %w[done done done],
     %w[cancel cancelled failed]].each do |action, status, state|
      [false, true].each do |idempotent|
        body = receipt('state' => state, 'idempotent' => idempotent, 'extra' => 'future-field')
        body['claim']['status'] = status
        body['claim'].merge!('by' => nil, 'at' => nil) if %w[release cancel].include?(action)
        client, transport = client(status: 200, body: body)
        assert_equal body, client.live.claim('AB12CD', NOTIFICATION_ID.upcase, action.to_sym)
        assert_equal 1, transport.requests.size
        assert_equal({ 'action' => action }, json_body(transport.last))
      end
    end
  end

  def test_release_past_the_deadline_resolves_with_the_expired_receipt
    [false, true].each do |idempotent|
      body = expired_release('idempotent' => idempotent, 'extra' => 'future-field')
      client, transport = client(status: 200, body: body)
      result = client.live.claim('AB12CD', NOTIFICATION_ID, 'release')
      assert_equal body, result
      assert_equal 'expired', result['claim']['status']
      assert_equal 'failed', result['state']
      assert_equal 1, transport.requests.size
    end
  end

  def test_the_expired_receipt_is_release_only_and_only_as_expired_with_state_failed
    wrong_pair = lambda do |status, state|
      expired_release('state' => state, 'claim' => expired_release['claim'].merge('status' => status))
    end
    cases = [
      *%w[claim done cancel].map { |action| [action, expired_release] },
      ['release', wrong_pair.call('expired', 'running')], ['release', wrong_pair.call('expired', 'done')],
      ['release', wrong_pair.call('open', 'failed')], ['release', wrong_pair.call('unfinished', 'failed')],
      ['release', wrong_pair.call('cancelled', 'failed')],
      ['release', expired_release('notification_id' => 'another-notification')],
      ['release', expired_release('claim' => expired_release['claim'].merge('late' => 'false'))],
      ['release', expired_release('claim' => expired_release['claim'].merge('at' => '1794146700'))]
    ]
    cases.each do |action, body|
      client, transport = client(status: 200, body: body)
      assert_error('invalid_response', status: 0) { client.live.claim('AB12CD', NOTIFICATION_ID, action) }
      assert_equal 1, transport.requests.size, 'the POST is never repeated'
    end
  end

  def test_malformed_or_misattributed_receipts_are_invalid_response
    without = ->(hash, key) { hash.reject { |k, _| k == key } }
    changes = [
      { 'status' => 'open' }, { 'status' => 'other' }, { 'by' => [] }, { 'by' => { 'name' => 'Alex' } },
      { 'by' => { 'id' => 'member-1' } }, { 'by' => 'Alex' }, { 'at' => '1794146700' }, { 'late' => 0 }
    ]
    bodies = [nil, [], {}, true, 1, receipt('notification_id' => 'another-notification'),
              without.call(receipt, 'notification_id'), receipt('correlation_id' => ''), receipt('idempotent' => 'true'),
              without.call(receipt, 'idempotent'), receipt('state' => 'done'), receipt('claim' => nil)]
    bodies += changes.map { |change| receipt.merge('claim' => receipt['claim'].merge(change)) }
    bodies << receipt.merge('claim' => without.call(receipt['claim'], 'at'))
    bodies << receipt.merge('claim' => without.call(receipt['claim'], 'by'))
    bodies.each do |body|
      client, transport = client(status: 200, body: body.nil? ? 'null' : body)
      assert_error('invalid_response', status: 0) { client.live.claim('AB12CD', NOTIFICATION_ID, 'claim') }
      assert_equal 1, transport.requests.size, body.inspect
    end
  end

  def test_claim_refusals_keep_status_code_and_body
    [[409, 'claim_conflict'], [422, 'claim_own_request'], [403, 'forbidden'], [404, 'claim_not_found']].each do |status, code|
      body = { 'code' => code, 'message' => 'Refused' }
      body.merge!('claim' => receipt['claim'], 'state' => 'running') if [409, 422].include?(status)
      client, transport = client(status: status, body: body)
      error = assert_error(code, status: status) { client.live.claim('AB12CD', NOTIFICATION_ID, 'claim') }
      assert_equal body, error.body
      assert_equal 1, transport.requests.size
    end
    assert_equal 'Alex', receipt['claim']['by']['name']
  end

  def test_claim_validates_before_any_request
    client, transport = client(status: 200, body: receipt)
    assert_error('invalid_request') { client.live.claim('AB12CD', '', 'claim') }
    assert_error('invalid_request') { client.live.claim('', NOTIFICATION_ID, 'claim') }
    ['hold', '', nil, 3, 'toString', 'CLAIM'].each do |action|
      assert_error('invalid_request') { client.live.claim('AB12CD', NOTIFICATION_ID, action) }
    end
    assert_empty transport.requests
  end

  def test_the_claim_codes_are_exported
    assert_equal %w[claim_conflict claim_own_request claim_private_rooms_only claim_not_found claim_request_invalid
                    claim_must_start_running claim_deadline_out_of_range], PingRoom::LIVE_CLAIM_ERROR_CODES
  end

  # ---- builders ----------------------------------------------------------

  def test_builders_stamp_their_template_and_pass_content_through
    assert_equal(
      { 'correlation_id' => 'deploy-1',
        'live_status' => { 'template' => 'progress', 'state' => 'running', 'progress' => 0.4, 'message' => 'Building' } },
      PingRoom::LiveStatus.progress('deploy-1', { state: 'running', progress: 0.4, message: 'Building' })
    )
    ping = PingRoom::LiveStatus.steps('rel-1', state: 'running', steps: %w[Build Ship], current_step: 0)
    assert_equal 'steps', ping['live_status']['template']
    assert_equal %w[Build Ship], ping['live_status']['steps']
  end

  def test_alert_sets_the_category_not_a_template
    ping = PingRoom::LiveStatus.alert('incident-1', state: 'running', message: '5xx climbing')
    assert_equal 'alert', ping['live_status']['category']
    refute ping['live_status'].key?('template')
  end

  def test_terminal_builders_stay_sparse
    assert_equal({ 'correlation_id' => 'deploy-1', 'live_status' => { 'state' => 'done', 'message' => 'Live' } },
                 PingRoom::LiveStatus.done('deploy-1', 'Live'))
    assert_equal({ 'state' => 'failed' }, PingRoom::LiveStatus.failed('deploy-1')['live_status'])
    assert_equal({ 'state' => 'done' }, PingRoom::LiveStatus.done('deploy-1', '')['live_status'])
    assert_equal 'Why', PingRoom::LiveStatus.failed('d', 'Why', { title: 'T' })['live_status']['message']
    assert_equal 'T', PingRoom::LiveStatus.failed('d', 'Why', { title: 'T' })['title']
  end

  def test_builders_merge_the_rest_of_the_ping_body
    ping = PingRoom::LiveStatus.status('c1', { state: 'running' }, { title: 'Deploy', action: 2, requires_ack: true })
    assert_equal({ 'title' => 'Deploy', 'action' => 2, 'requires_ack' => true },
                 ping.except('correlation_id', 'live_status'))
  end

  def test_every_template_has_a_builder_that_stamps_it
    PingRoom::LiveStatus::TEMPLATES.each do |template|
      assert_respond_to PingRoom::LiveStatus, template
      assert_equal template, PingRoom::LiveStatus.public_send(template, 'c', state: 'running')['live_status']['template']
    end
  end

  def test_claim_timer_value_stats_progress_segments_carry_their_fields
    claim = PingRoom::LiveStatus.claim('milk-1', { state: 'running', deadline_at: 1_794_148_500 }, { title: 'Buy milk' })
    assert_equal({ 'correlation_id' => 'milk-1', 'title' => 'Buy milk',
                   'live_status' => { 'template' => 'claim', 'state' => 'running', 'deadline_at' => 1_794_148_500 } }, claim)
    timer = PingRoom::LiveStatus.timer('build-9', { state: 'running', started_at: 1_794_146_700 }, { title: 'Build' })
    assert_equal 1_794_146_700, timer['live_status']['started_at']
    value = PingRoom::LiveStatus.value('mrr-1', state: 'running', value: '$12.4k', value_label: 'MRR', delta: '+3.2%', trend: 'up')
    assert_equal %w[template state value value_label delta trend], value['live_status'].keys
    stats = PingRoom::LiveStatus.stats('h-2', { state: 'running', stats: [{ label: 'RPS', value: '1.2k' }] * 4 })
    assert_equal({ 'label' => 'RPS', 'value' => '1.2k' }, stats['live_status']['stats'].first)
    segments = PingRoom::LiveStatus.progress('m-5', { state: 'running', segments: 5, current_segment: 2 }, { title: 'M' })
    assert_equal 5, segments['live_status']['segments']
    assert_equal 2, segments['live_status']['current_segment']
  end

  def test_the_builders_do_not_enforce_the_server_limits
    ping = PingRoom::LiveStatus.value('c', state: 'running', value: 'x' * 100)
    assert_equal 100, ping['live_status']['value'].length
  end

  def test_the_new_layouts_reach_the_wire_through_push
    client, transport = client(status: 201, body: { 'state' => 'started' })
    client.live.push('AB12CD', PingRoom::LiveStatus.stats('health-2', { state: 'running',
                                                                        stats: [{ label: 'a', value: '1' }] * 4 },
                                                          { title: 'Prod health' }))
    assert_equal 'stats', json_body(transport.last)['live_status']['template']
    assert_equal 4, json_body(transport.last)['live_status']['stats'].length
  end
end
