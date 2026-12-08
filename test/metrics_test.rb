# frozen_string_literal: true

require_relative 'test_helper'

# Expectations come from sdk/test/metrics.test.mjs.
class MetricsTest < Minitest::Test
  HOOK = 'https://api.pingroom.io/api/webhooks/AB12/secret'

  def stored(overrides = {})
    { 'key' => 'mrr', 'label' => 'MRR', 'format' => 'currency', 'unit' => 'USD', 'value' => 12_400,
      'value_updated_at' => '2026-11-11T08:12:30.000000Z' }.merge(overrides)
  end

  def test_the_limits_mirror_the_server
    assert_equal 8, PingRoom::MetricRules::MAX_METRICS_PER_ROOM
    assert_equal %w[number currency percent unit text], PingRoom::MetricRules::METRIC_FORMATS
    assert_equal %w[metrics_limit_reached metric_not_found metric_exists], PingRoom::METRIC_ERROR_CODES
  end

  def test_list_returns_the_metrics_and_the_limit
    client, transport = client(status: 200, body: { 'metrics' => [stored, stored('key' => 'status')], 'limit' => 8 })
    result = client.metrics.list('ab12')
    assert_equal 8, result['limit']
    assert_equal %w[mrr status], result['metrics'].map { |m| m['key'] }
    assert_equal ['GET', '/api/agent/rooms/ab12/metrics'], [transport.last.http_method, path_of(transport.last)]
    assert_equal "Bearer #{TOKEN}", transport.last.headers['Authorization']
  end

  def test_set_puts_the_lowercased_key_with_only_the_fields_given
    client, transport = client { |request, _n| TestSupport.response(status: 201, body: stored(JSON.parse(request.body))) }
    created = client.metrics.set('ab12', ' MRR ', value: 12_400, label: 'MRR', format: 'currency', unit: 'usd')
    assert_equal 'mrr', created['key']
    request = transport.requests[0]
    assert_equal 'PUT', request.http_method
    assert_equal '/api/agent/rooms/ab12/metrics/mrr', path_of(request)
    assert_equal({ 'value' => 12_400, 'label' => 'MRR', 'format' => 'currency', 'unit' => 'usd' }, json_body(request))
    client.metrics.set('ab12', 'mrr', value: 12_650)
    assert_equal({ 'value' => 12_650 }, json_body(transport.requests[1]))
  end

  def test_set_accepts_every_value_the_server_accepts
    client, transport = client(status: 200, body: stored)
    [[{ value: 0 }, 0], [{ value: -3.5 }, -3.5], [{ value: 1e15 }, 1e15], [{ value: -(10**15) }, -(10**15)],
     [{ value: '12.50' }, '12.50'], [{ value: '-0.5', format: 'percent' }, '-0.5'], [{ value: 'All clear' }, 'All clear'],
     [{ value: 'é' * 24, format: 'text' }, 'é' * 24], [{ value: '42', format: 'text' }, '42'],
     [{ value: 'NaN', format: 'text' }, 'NaN'], [{ value: 240, format: 'unit', unit: 'abcdefgh' }, 240],
     [{ value: 1, format: 'currency', unit: 'zzz' }, 1]].each do |input, value|
      client.metrics.set('ab12', 'k', **input)
      assert_equal value, json_body(transport.last)['value'], input.inspect
    end
    assert_equal 12, transport.requests.size
  end

  REFUSED = [
    ['', { value: 1 }, /`key` must be 1–40/], ['bad key', { value: 1 }, /`key` must be 1–40/],
    ['a.b', { value: 1 }, /`key` must be 1–40/], ['-a', { value: 1 }, /`key` must be 1–40/],
    ['a' * 41, { value: 1 }, /`key` must be 1–40/], [5, { value: 1 }, /`key` must be a string/],
    ['k', { value: nil }, /`value` is required/], ['k', { value: true }, /`value` must be a number or a string/],
    ['k', { value: [1] }, /`value` must be a number or a string/], ['k', { value: {} }, /`value` must be a number or a string/],
    ['k', { value: Float::NAN }, /finite number/], ['k', { value: Float::INFINITY }, /finite number/],
    ['k', { value: -Float::INFINITY, format: 'number' }, /finite number/],
    ['k', { value: 1e15 + 1e6 }, /absolute value of at most 1000000000000000/],
    ['k', { value: (10**15) + 1 }, /absolute value of at most 1000000000000000/],
    ['k', { value: '1000000000000001', format: 'number' }, /absolute value of at most/],
    ['k', { value: 'abc', format: 'number' }, /`value` must be a number for the number format/],
    ['k', { value: '1e5', format: 'number' }, /must be a number/], ['k', { value: 'NaN', format: 'percent' }, /must be a number/],
    ['k', { value: '0x10', format: 'unit', unit: 'ms' }, /must be a number/],
    ['k', { value: 'x' * 25 }, /1–24 characters/], ['k', { value: "a\nb" }, /control characters/],
    ['k', { value: 5, format: 'text' }, /must be a string for the text format/],
    ['k', { value: 'x' * 25, format: 'text' }, /1–24 characters for the text format/],
    ['k', { value: 1, format: 'money' }, /`format` must be one of: number, currency, percent, unit, text/],
    ['k', { value: 1, format: nil }, /`format` must be one of/],
    ['k', { value: 1, label: '' }, /`label` must be 1–24/], ['k', { value: 1, label: 'x' * 25 }, /`label` must be 1–24/],
    ['k', { value: 1, label: "a\tb" }, /`label` must not contain control characters/],
    ['k', { value: 1, label: 5 }, /`label` must be a string/], ['k', { value: 1, label: nil }, /`label` must be a string/],
    ['k', { value: 1, format: 'number', unit: 'ms' }, /only allowed with the currency and unit formats/],
    ['k', { value: 'a', format: 'text', unit: 'ms' }, /only allowed with the currency and unit formats/],
    ['k', { value: 1, format: 'percent', unit: '%' }, /only allowed with the currency and unit formats/],
    ['k', { value: 1, format: 'currency', unit: 'US' }, /ISO 4217 code/],
    ['k', { value: 1, format: 'currency', unit: 'USDX' }, /ISO 4217 code/],
    ['k', { value: 1, format: 'currency', unit: '123' }, /ISO 4217 code/],
    ['k', { value: 1, format: 'unit', unit: 'abcdefghi' }, /`unit` must be 1–8/],
    ['k', { value: 1, format: 'unit', unit: '' }, /`unit` must be 1–8/]
  ].freeze

  def test_set_refuses_a_write_the_server_would_refuse_before_any_request
    client, transport = client(status: 200, body: stored)
    REFUSED.each do |key, input, expected|
      error = assert_error('invalid_request') { client.metrics.set('ab12', key, **input) }
      assert_match expected, error.message, "#{key.inspect} #{input.inspect}"
    end
    assert_empty transport.requests
  end

  def test_label_unit_and_text_limits_count_code_points
    client, = client(status: 200, body: stored)
    client.metrics.set('ab12', 'k', value: 1, label: '😀' * 24)
    assert_error('invalid_request') { client.metrics.set('ab12', 'k', value: 1, label: '😀' * 25) }
    client.metrics.set('ab12', 'k', value: '😀' * 24, format: 'text')
    assert_error('invalid_request') { client.metrics.set('ab12', 'k', value: '😀' * 25, format: 'text') }
  end

  def test_a_text_value_is_counted_after_the_servers_trim_and_sent_as_given
    client, transport = client(status: 200, body: stored)
    # Laravel's TrimStrings strips Unicode whitespace and invisible characters
    # before the 24-character cap is checked.
    padded = " \u00a0#{'x' * 24}\u200b\u3000"
    client.metrics.set('ab12', 'k', value: padded)
    assert_equal padded, json_body(transport.last)['value']
    client.metrics.set('ab12', 'k', value: padded, format: 'text')
    assert_equal padded, json_body(transport.last)['value']
    error = assert_raises(PingRoom::Error) { client.metrics.set('ab12', 'k', value: " #{'x' * 25} ", format: 'text') }
    assert_match(/1–24 characters for the text format/, error.message)
    assert_equal 2, transport.requests.length
  end

  def test_delete_sends_delete_for_the_lowercased_key_and_returns_nil
    client, transport = client(status: 200, body: { 'message' => 'Metric deleted successfully' })
    assert_nil client.metrics.delete('ab12', 'MRR')
    assert_equal ['DELETE', '/api/agent/rooms/ab12/metrics/mrr'], [transport.last.http_method, path_of(transport.last)]
    assert_error('invalid_request') { client.metrics.delete('ab12', '..') }
    assert_error('invalid_request') { client.metrics.delete('ab12', 'bad key') }
    client, = client(status: 404, body: { 'message' => 'Metric not found', 'code' => 'metric_not_found' })
    assert_error('metric_not_found', status: 404) { client.metrics.delete('ab12', 'gone') }
  end

  def test_a_refusal_carries_its_code_status_and_message
    [[422, 'metrics_limit_reached'], [403, 'feature_disabled'], [403, 'insufficient_scope']].each do |status, code|
      client, = client(status: status, body: { 'code' => code, 'message' => "msg #{code}" })
      error = assert_error(code, status: status) { client.metrics.set('ab12', 'full', value: 1) }
      assert_equal "msg #{code}", error.message
    end
    assert_includes PingRoom::COMMON_ERROR_CODES, 'feature_disabled'
  end

  def test_normalize_key_trims_lowercases_ascii_only_and_checks_the_stored_shape
    assert_equal 'open-tickets_2', PingRoom::MetricRules.normalize_key('  Open-Tickets_2  ')
    ['É', 'İ', nil].each { |key| assert_error('invalid_request') { PingRoom::MetricRules.normalize_key(key) } }
  end

  # ---- an incoming webhook's `metric` ------------------------------------

  def test_send_incoming_posts_a_top_level_metric_and_returns_the_stored_metric
    transport = FakeTransport.new(status: 201, body: { 'success' => true, 'metric' => stored })
    metric = { key: 'MRR', value: 12_400, label: 'MRR', format: 'currency', unit: 'USD' }
    result = PingRoom::Webhook.send_incoming(HOOK, { metric: metric }, transport: transport)
    assert_equal 'mrr', result['metric']['key']
    assert_nil result['unchanged']
    assert_equal({ 'metric' => { 'key' => 'MRR', 'value' => 12_400, 'label' => 'MRR', 'format' => 'currency', 'unit' => 'USD' } },
                 json_body(transport.last))
    refute transport.last.headers.key?('Authorization')
  end

  def test_a_repeated_metric_value_is_reported_unchanged
    transport = FakeTransport.new(status: 200, body: { 'success' => true, 'unchanged' => true, 'metric' => stored })
    assert PingRoom::Webhook.send_incoming(HOOK, { metric: { key: 'mrr', value: 12_400 } }, transport: transport)['unchanged']
  end

  def test_send_incoming_validates_a_metric_like_set_and_refuses_it_with_live_status
    transport = FakeTransport.new(status: 200, body: { 'success' => true })
    [
      [{ metric: { key: 'bad key', value: 1 } }, /`metric.key` must be 1–40/],
      [{ metric: { key: 'mrr' } }, /`metric.value` is required/],
      [{ metric: { key: 'mrr', value: Float::NAN } }, /finite number/],
      [{ metric: { key: 'mrr', value: 1, format: 'currency', unit: 'US' } }, /`metric.unit` for the currency format/],
      [{ metric: { key: 'mrr', value: 1, format: 'number', unit: 'ms' } }, /`metric.unit` is only allowed/],
      [{ metric: { key: 'mrr', value: 'x' * 25, format: 'text' } }, /`metric.value` must be 1–24/],
      [{ metric: 'mrr' }, /`metric` must be an object/], [{ metric: nil }, /`metric` must be an object/],
      [{ metric: [1] }, /`metric` must be an object/],
      [{ metric: { key: 'mrr', value: 1 }, live_status: { state: 'running' }, correlation_id: 'c' },
       /cannot be combined with `live_status`/]
    ].each do |payload, expected|
      error = assert_error('invalid_request') { PingRoom::Webhook.send_incoming(HOOK, payload, transport: transport) }
      assert_match expected, error.message, payload.inspect
    end
    assert_empty transport.requests
  end

  def test_send_incoming_surfaces_the_envelope_refusals_of_a_metric
    transport = FakeTransport.new(status: 422, body: { 'success' => false, 'error' => 'metrics_limit_reached',
                                                       'code' => 'metrics_limit_reached', 'message' => 'Maximum of 8 metrics per room reached.' })
    assert_error('metrics_limit_reached', status: 422) do
      PingRoom::Webhook.send_incoming(HOOK, { metric: { key: 'ninth', value: 1 } }, transport: transport)
    end
  end
end
