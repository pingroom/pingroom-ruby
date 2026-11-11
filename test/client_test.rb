# frozen_string_literal: true

require_relative 'test_helper'
require 'pp'

class ClientTest < Minitest::Test
  OK = { status: 200, body: { 'ok' => true } }.freeze

  def test_defaults_and_headers
    client, transport = client(OK)
    client.notifications.get('n1')
    request = transport.last
    assert_equal 'GET', request.http_method
    assert_equal 'https://api.pingroom.io/api/agent/notifications/n1', request.url
    assert_equal "Bearer #{TOKEN}", request.headers['Authorization']
    assert_equal 'application/json', request.headers['Accept']
    assert_equal "pingroom-ruby/#{PingRoom::VERSION}", request.headers['User-Agent']
    assert_nil request.body
    assert_equal 30, request.timeout
  end

  def test_version_is_in_one_place
    assert_equal '0.1.0', PingRoom::VERSION
    spec = Gem::Specification.load(File.expand_path('../pingroom.gemspec', __dir__))
    assert_equal PingRoom::VERSION, spec.version.to_s
    assert_equal Gem::Requirement.new('>= 3.1'), spec.required_ruby_version
    assert_empty spec.runtime_dependencies
  end

  def test_custom_user_agent_and_timeout
    client, transport = client(OK, user_agent: 'my-bot/2', timeout: 5)
    client.notifications.get('n1')
    assert_equal 'my-bot/2', transport.last.headers['User-Agent']
    assert_equal 5, transport.last.timeout
  end

  def test_rejects_a_bad_timeout_and_transport
    assert_raises(ArgumentError) { PingRoom::Client.new(timeout: 0) }
    assert_raises(ArgumentError) { PingRoom::Client.new(timeout: -1) }
    assert_raises(ArgumentError) { PingRoom::Client.new(transport: Object.new) }
  end

  def test_base_url_options_and_environment_fallbacks
    with_env('PINGROOM_API_URL' => nil, 'PINGROOM_BASE_URL' => nil) do
      assert_equal 'https://api.pingroom.io', PingRoom::Client.new.base_url
    end
    with_env('PINGROOM_API_URL' => 'https://api.example.test/', 'PINGROOM_BASE_URL' => 'https://other.test') do
      assert_equal 'https://api.example.test', PingRoom::Client.new.base_url
    end
    with_env('PINGROOM_API_URL' => '', 'PINGROOM_BASE_URL' => 'https://other.test/v1/') do
      assert_equal 'https://other.test/v1', PingRoom::Client.new.base_url
    end
    with_env('PINGROOM_API_URL' => 'https://env.test') do
      assert_equal 'https://explicit.test', PingRoom::Client.new(base_url: 'https://explicit.test').base_url
    end
  end

  def test_base_url_path_prefix_is_kept_and_query_dropped
    client, transport = client(OK, base_url: 'https://gw.example.test:8443/pingroom/?x=1#frag')
    client.notifications.get('n1')
    assert_equal 'https://gw.example.test:8443/pingroom/api/agent/notifications/n1', transport.last.url
  end

  def test_https_is_required_for_credentials
    error = assert_error('insecure_url') { PingRoom::Client.new(base_url: 'http://api.evil.com') }
    assert_match(/insecure/, error.message)
    assert_error('insecure_url') { PingRoom::Client.new(base_url: 'ftp://api.evil.com') }
    assert_error('invalid_url') { PingRoom::Client.new(base_url: 'not a url') }
    assert_error('invalid_url') { PingRoom::Client.new(base_url: '') }
  end

  def test_http_is_allowed_for_loopback_and_when_opted_in
    %w[http://localhost:8000 http://127.0.0.1:3000 http://[::1]:3000 http://app.localhost].each do |url|
      assert PingRoom::Client.new(base_url: url), url
    end
    assert PingRoom::Client.new(base_url: 'http://internal.example.test', allow_insecure: true)
  end

  def test_an_invalid_base_url_error_never_echoes_the_url
    error = assert_error('invalid_url') { PingRoom::Client.new(base_url: 'secret-path-value') }
    refute_includes error.message, 'secret-path-value'
  end

  def test_the_token_never_appears_in_rendered_output
    client, = client(OK)
    renderings = [
      client.inspect, client.to_s, client.to_s, format('%p %s', client, client), client.to_h.inspect,
      PP.pp(client, +''), client.notifications.inspect, client.questions.to_s, JSON.generate(client.to_h),
      JSON.generate(PingRoom::Secret.new(TOKEN)), PP.pp(PingRoom::Secret.new(TOKEN), +'')
    ]
    renderings.each { |text| refute_includes text, TOKEN }
    assert_includes client.inspect, '[redacted]'
    assert_equal({ base_url: 'https://api.pingroom.io', token: '[redacted]' }, client.to_h)
    assert_equal TOKEN, client.token, 'the credential stays readable through the explicit accessor'
    assert_nil PingRoom::Client.new.to_h[:token]
  end

  def test_the_token_never_appears_in_a_transport_request_dump_or_error_message
    client, transport = client(status: 403, body: { 'code' => 'forbidden', 'message' => 'no' })
    error = assert_error('forbidden', status: 403) { client.notifications.get('n1') }
    refute_includes error.message, TOKEN
    refute_includes error.inspect, TOKEN
    refute_includes error.body.to_s, TOKEN
    refute_includes transport.last.inspect, TOKEN
    assert_includes transport.last.inspect, '[redacted]'
  end

  def test_a_token_a_transport_puts_in_its_own_error_is_scrubbed
    failing = ->(_request, _n) { raise IOError, "boom while sending Bearer #{TOKEN}" }
    client = PingRoom::Client.new(token: TOKEN, transport: FakeTransport.new(&failing))
    error = assert_error('network_error') { client.notifications.get('n1') }
    refute_includes error.message, TOKEN
    assert_includes error.message, '[redacted]'
  end

  def test_token_setter_changes_the_bearer
    client, transport = client(OK)
    client.token = 'tok2'
    client.notifications.get('n1')
    assert_equal 'Bearer tok2', transport.last.headers['Authorization']
  end

  def test_a_call_without_a_token_raises_before_sending
    transport = FakeTransport.new(OK)
    client = PingRoom::Client.new(transport: transport)
    assert_error('no_token') { client.notifications.get('n1') }
    client.token = ''
    assert_error('no_token') { client.notifications.get('n1') }
    assert_empty transport.requests
  end

  def test_pingroom_new_builds_a_client
    assert_instance_of PingRoom::Client, PingRoom.new(token: 'x')
  end

  # ---- error mapping -----------------------------------------------------

  def test_maps_status_code_message_body
    client, = client(status: 403, body: { 'code' => 'room_not_granted', 'message' => 'Outside the grant.' })
    error = assert_error('room_not_granted', status: 403) { client.notifications.get('n1') }
    assert_equal 'Outside the grant.', error.message
    assert_equal({ 'code' => 'room_not_granted', 'message' => 'Outside the grant.' }, error.body)
    assert_nil error.retry_after
    assert_kind_of StandardError, error
  end

  def test_falls_back_to_the_error_field_then_the_status
    client, = client({ status: 429, body: { 'error' => 'cooldown_active', 'retry_after' => 5 } })
    error = assert_error('cooldown_active', status: 429) { client.notifications.get('n1') }
    assert_equal 'cooldown_active', error.message
    assert_equal 5, error.retry_after

    client, = client(status: 500, body: {})
    error = assert_error(nil, status: 500) { client.notifications.get('n1') }
    assert_equal 'HTTP 500', error.message
  end

  def test_retry_after_header_is_read_only_when_numeric_and_the_body_wins
    client, = client(status: 429, body: {}, headers: { 'Retry-After' => '7' })
    assert_equal 7, error_for { client.notifications.get('n1') }.retry_after
    client, = client(status: 429, body: {}, headers: { 'Retry-After' => 'Wed, 21 Oct 2026 07:28:00 GMT' })
    assert_nil error_for { client.notifications.get('n1') }.retry_after
    client, = client(status: 429, body: { 'retry_after' => 2 }, headers: { 'Retry-After' => '9' })
    assert_equal 2, error_for { client.notifications.get('n1') }.retry_after
  end

  def test_a_non_json_error_body_keeps_its_status_and_text
    client, = client(status: 502, body: '<html>Bad gateway</html>')
    error = assert_error(nil, status: 502) { client.notifications.get('n1') }
    assert_equal '<html>Bad gateway</html>', error.body
  end

  def test_a_2xx_with_a_body_that_is_not_json_is_invalid_response
    ['<html>Please sign in to the hotspot</html>', 'OK', '{"rooms": [', 'undefined'].each do |text|
      [200, 201, 202].each do |status|
        client, = client(status: status, body: text)
        error = assert_error('invalid_response', status: 0) { client.notifications.get('n1') }
        assert_match(/HTTP #{status}/, error.message)
      end
    end
    client, = client(status: 200, body: "<html>#{'x' * 5000}</html>")
    assert_operator error_for { client.notifications.get('n1') }.body.length, :<=, 512
  end

  def test_empty_204_whitespace_and_null_bodies_are_successes
    [[204, nil, nil], [200, '', nil], [202, '', nil], [200, " \n", nil], [200, 'null', nil], [200, '[]', []],
     [200, '{"ok":true}', { 'ok' => true }]].each do |status, body, expected|
      client, = client(status: status, body: body)
      actual = client.notifications.get('n1')
      expected.nil? ? assert_nil(actual, "#{status} #{body.inspect}") : assert_equal(expected, actual)
    end
  end

  def test_response_body_is_returned_as_plain_hashes_with_unknown_fields_kept
    body = { 'id' => 'n1', 'message' => 'hi', 'brand_new_field' => { 'nested' => [1, 2] } }
    client, = client(status: 200, body: body)
    assert_equal body, client.notifications.get('n1')
  end

  # ---- transport failures ------------------------------------------------

  def test_a_transport_failure_is_a_network_error_with_the_cause
    client = PingRoom::Client.new(token: TOKEN, transport: FakeTransport.new { raise IOError, 'connection reset' })
    error = assert_error('network_error', status: 0) { client.notifications.get('n1') }
    assert_instance_of PingRoom::NetworkError, error
    assert_equal 'Network request failed: connection reset', error.message
    assert_instance_of IOError, error.cause
  end

  def test_a_transport_timeout_passes_through
    client = PingRoom::Client.new(token: TOKEN, transport: FakeTransport.new { raise PingRoom::TimeoutError })
    error = assert_error('timeout') { client.notifications.get('n1') }
    assert_instance_of PingRoom::TimeoutError, error
    assert_equal 'Request timed out', error.message
  end

  def test_error_classes
    assert_operator PingRoom::TimeoutError, :<, PingRoom::Error
    assert_operator PingRoom::NetworkError, :<, PingRoom::Error
    assert_operator PingRoom::Error, :<, StandardError
  end

  def test_a_transport_answer_that_is_not_a_response_is_refused
    client = PingRoom::Client.new(token: TOKEN, transport: ->(_request) { 'nope' })
    assert_error('invalid_response') { client.notifications.get('n1') }
  end

  # ---- redirects ---------------------------------------------------------

  def test_every_redirect_is_refused_whatever_location_says
    [300, 301, 302, 303, 304, 307, 308].each do |status|
      ['https://elsewhere.invalid/collect', 'https://api.pingroom.io/other', '/relative'].each do |location|
        client, transport = client(status: status, headers: { 'Location' => location }, body: '')
        error = assert_error('redirect_refused', status: status) { client.questions.ask('AB12', prompt: 'Ship?') }
        assert_match(/never forwarded/, error.message)
        assert_equal 1, transport.requests.size, 'a redirect is never followed'
      end
    end
  end

  def test_a_refused_redirect_applies_to_raw_reads_and_uploads_too
    client, transport = client(status: 307, headers: { 'Location' => 'https://elsewhere.invalid/' })
    assert_error('redirect_refused') { client.attachments.content('att') }
    assert_error('redirect_refused') { client.attachments.upload(content: 'x', filename: 'a.txt') }
    assert_equal 2, transport.requests.size
  end

  # ---- paths -------------------------------------------------------------

  def test_path_parameters_are_encoded_and_dot_segments_refused
    client, transport = client(OK)
    client.notifications.get('n/1 ?')
    assert_equal '/api/agent/notifications/n%2F1%20%3F', path_of(transport.last)
    ['', '.', '..'].each do |segment|
      assert_error('invalid_request') { client.approvals.get(segment) }
      assert_error('invalid_request') { client.live.get('AB12', segment) }
    end
    client.approvals.get('..a')
    assert_equal '/api/agent/approvals/..a', path_of(transport.last)
    assert_equal 2, transport.requests.size
  end

  def test_the_http_client_refuses_an_absolute_url
    transport = FakeTransport.new(OK)
    http = PingRoom::HttpClient.new(base_url: 'https://api.pingroom.io', token: TOKEN, transport: transport)
    ['https://elsewhere.invalid/collect', 'HTTP://elsewhere.invalid/', 'javascript:alert(1)'].each do |path|
      assert_error('invalid_request') { http.request('GET', path) }
    end
    assert_empty transport.requests
    http.request('GET', 'api/agent/rooms')
    assert_equal 'https://api.pingroom.io/api/agent/rooms', transport.last.url
  end

  def test_query_values_are_form_encoded_and_nil_is_left_out
    client, transport = client(status: 200, body: { 'notifications' => [], 'cursor' => 'c' })
    client.notifications.wait(after: 'cur 1&x', timeout: 5.0, limit: nil, tag: 'a-b')
    assert_equal({ 'after' => 'cur 1&x', 'timeout' => '5', 'tag' => 'a-b' }, query_of(transport.last))
    assert_includes transport.last.url, 'after=cur+1%26x'
  end
end
