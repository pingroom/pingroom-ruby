# frozen_string_literal: true

require_relative 'test_helper'

# Expectations come from sdk/test/notifications.test.mjs, replace.test.mjs,
# withdraw.test.mjs and tags.test.mjs.
class NotificationsTest < Minitest::Test
  PING = { 'id' => 'n1', 'message' => 'Build 41: green', 'action_number' => nil, 'action_icon' => nil,
           'trigger_source' => 'manual', 'created_at' => 'now', 'edited_at' => '2026-11-11T12:00:00.000000Z' }.freeze

  def test_list_sends_the_filters_and_adds_room_code
    page = { 'current_page' => 1, 'per_page' => 25, 'total' => 3, 'last_page' => 1,
             'next_page_url' => nil, 'prev_page_url' => nil, 'cursor_like' => 'kept',
             'data' => [
               { 'id' => 'a', 'room' => { 'id' => 'r1', 'invite_code' => 'AB12', 'name' => 'Ops' } },
               { 'id' => 'b', 'room' => nil },
               { 'id' => 'c' }
             ] }
    client, transport = client(status: 200, body: page)
    result = client.notifications.list(type: 'sent', room_id: 'r1', tag: 'deploy', date: '2026-11-11', limit: 10, page: 2)
    request = transport.last
    assert_equal 'GET', request.http_method
    assert_equal '/api/agent/notifications', path_of(request)
    assert_equal({ 'type' => 'sent', 'room_id' => 'r1', 'tag' => 'deploy', 'date' => '2026-11-11', 'limit' => '10',
                   'page' => '2' }, query_of(request))
    assert_equal({ 'id' => 'r1', 'invite_code' => 'AB12', 'name' => 'Ops', 'code' => 'AB12' }, result['data'][0]['room'])
    assert_equal({ 'id' => 'b' }, result['data'][1], 'a falsy room is dropped, as in the TypeScript SDK')
    assert_equal({ 'id' => 'c' }, result['data'][2])
    assert_equal 'kept', result['cursor_like']
    assert_equal 3, result['total']
  end

  def test_list_without_filters_sends_no_query_and_maps_the_deprecated_page_size
    client, transport = client(status: 200, body: { 'data' => [] })
    client.notifications.list
    assert_equal({}, query_of(transport.last))
    refute_includes transport.last.url, '?'
    client.notifications.list(notifications_per_page: 7)
    assert_equal({ 'limit' => '7' }, query_of(transport.last))
    client.notifications.list(limit: 3, notifications_per_page: 7)
    assert_equal({ 'limit' => '3' }, query_of(transport.last))
  end

  def test_list_refuses_a_bad_tag_and_a_page_that_is_not_a_page
    client, transport = client(status: 200, body: { 'data' => [] })
    assert_error('invalid_request') { client.notifications.list(tag: '-bad') }
    assert_empty transport.requests
    client, = client(status: 200, body: { 'nope' => 1 })
    assert_error('invalid_response') { client.notifications.list }
  end

  def test_get_fetches_one_notification_and_encodes_its_id
    client, transport = client(status: 200, body: { 'id' => 'n/1 ?', 'action_state' => { 'status' => 'open' } })
    result = client.notifications.get('n/1 ?')
    assert_equal 'open', result['action_state']['status']
    assert_equal '/api/agent/notifications/n%2F1%20%3F', path_of(transport.last)
    assert_error('invalid_request') { client.notifications.get(' ') }
  end

  def test_wait_sends_cursor_timeout_limit_and_tag_and_extends_the_http_deadline
    client, transport = client(status: 200, body: { 'notifications' => [{ 'id' => 'n2' }], 'cursor' => 'cur2' })
    result = client.notifications.wait(after: 'cur1', timeout: 5, limit: 10, tag: 'Deploy')
    assert_equal 'cur2', result['cursor']
    request = transport.last
    assert_equal '/api/agent/notifications/wait', path_of(request)
    assert_equal({ 'after' => 'cur1', 'timeout' => '5', 'limit' => '10', 'tag' => 'Deploy' }, query_of(request))
    assert_equal 15, request.timeout
    client.notifications.wait
    assert_equal 30, transport.last.timeout, 'default hold 20 s plus the 10 s buffer'
    assert_equal({}, query_of(transport.last))
    client.notifications.wait(timeout: 0)
    assert_equal 10, transport.last.timeout
  end

  def test_wait_for_acknowledgement_is_one_bounded_poll
    state = { 'status' => 'acked', 'requires_ack' => true, 'acked_by' => { 'id' => 'u1', 'name' => 'Sam' } }
    client, transport = client(status: 200, body: { 'id' => 'n/1', 'action_state' => state })
    result = client.notifications.wait_for_acknowledgement('n/1', timeout: 7)
    assert_equal 'Sam', result['action_state']['acked_by']['name']
    assert_equal '/api/agent/notifications/n%2F1/ack/wait', path_of(transport.last)
    assert_equal({ 'timeout' => '7' }, query_of(transport.last))
    assert_equal 17, transport.last.timeout
    assert_equal 1, transport.requests.size
  end

  # ---- replace -----------------------------------------------------------

  def test_replace_puts_the_new_text_and_sends_only_what_was_given
    client, transport = client(status: 200, body: PING)
    result = client.notifications.replace('ab12', 'n1', message: 'Build 41: green')
    assert_equal '2026-11-11T12:00:00.000000Z', result['edited_at']
    request = transport.last
    assert_equal 'PUT', request.http_method
    assert_equal '/api/agent/rooms/ab12/notifications/n1', path_of(request)
    assert_equal({ 'message' => 'Build 41: green' }, json_body(request))
    assert(request.headers.keys.none? { |name| name.casecmp?('idempotency-key') })
  end

  def test_replace_null_clears_and_unset_keeps
    client, transport = client(status: 200, body: PING)
    client.notifications.replace('ab12', 'n1', message: 'm', title: 'Deploy', data: { build: 41 })
    client.notifications.replace('ab12', 'n1', message: 'm', title: nil, data: nil)
    client.notifications.replace('ab12', 'n1', message: 'm', title: '')
    client.notifications.replace('ab12', 'n1', message: 'm', data: PingRoom::UNSET)
    bodies = transport.requests.map { |r| json_body(r) }
    assert_equal({ 'message' => 'm', 'title' => 'Deploy', 'data' => { 'build' => 41 } }, bodies[0])
    assert_equal({ 'message' => 'm', 'title' => nil, 'data' => nil }, bodies[1])
    assert_equal({ 'message' => 'm', 'title' => '' }, bodies[2])
    assert_equal({ 'message' => 'm' }, bodies[3])
    assert_includes transport.requests[1].body, '"title":null'
    assert_includes transport.requests[1].body, '"data":null'
  end

  def test_replace_encodes_both_path_segments_and_refuses_empty_ones
    client, transport = client(status: 200, body: PING)
    client.notifications.replace('ab 12', 'n/1', message: 'm')
    assert_equal '/api/agent/rooms/ab%2012/notifications/n%2F1', path_of(transport.last)
    assert_error('invalid_request') { client.notifications.replace('', 'n1', message: 'm') }
    assert_error('invalid_request') { client.notifications.replace('ab12', ' ', message: 'm') }
    assert_error('invalid_request') { client.notifications.replace('ab12', 'n1', message: '') }
    assert_error('invalid_request') { client.notifications.replace('ab12', 'n1', message: nil) }
    assert_equal 1, transport.requests.size
  end

  def test_replace_checks_length_data_and_refuses_buttons_before_sending
    client, transport = client(status: 200, body: PING)
    assert_error('invalid_request') { client.notifications.replace('ab12', 'n1', message: 'm' * 161) }
    assert_error('invalid_request') { client.notifications.replace('ab12', 'n1', message: 'm', title: 't' * 41) }
    assert_error('invalid_data') { client.notifications.replace('ab12', 'n1', message: 'm', data: [1]) }
    error = assert_error('invalid_data') do
      client.notifications.replace('ab12', 'n1', message: 'm', data: { actions: [{ label: 'x' }] })
    end
    assert_match(/A replacement cannot carry buttons/, error.message)
    assert_empty transport.requests
  end

  def test_every_replace_refusal_surfaces_its_status_and_code
    refusals = [[404, 'notification_not_found'], [403, 'not_ping_owner'], [422, 'unsupported_room'],
                [422, 'unsupported_question'], [422, 'unsupported_handoff'], [422, 'unsupported_live_status'],
                [422, 'unsupported_claim'], [422, 'unsupported_ack'], [422, 'unsupported_checklist'],
                [422, 'unsupported_source'], [422, 'unsupported_actions'], [409, 'replace_window_closed'],
                [409, 'replace_limit_reached'], [409, 'ping_withdrawn']]
    assert_equal refusals.map(&:last), PingRoom::REPLACE_ERROR_CODES
    refusals.each do |status, code|
      client, = client(status: status, body: { 'code' => code, 'message' => code })
      assert_error(code, status: status) { client.notifications.replace('ab12', 'n1', message: 'm') }
    end
  end

  # ---- withdraw ----------------------------------------------------------

  def test_withdraw_posts_an_empty_object
    client, transport = client(status: 200, body: PING.merge('withdrawn_at' => '2026-11-11T12:30:00.000000Z'))
    result = client.notifications.withdraw('ab 12', 'n/1')
    assert_equal '2026-11-11T12:30:00.000000Z', result['withdrawn_at']
    request = transport.last
    assert_equal 'POST', request.http_method
    assert_equal '/api/agent/rooms/ab%2012/notifications/n%2F1/withdraw', path_of(request)
    assert_equal '{}', request.body
    assert_equal 'application/json', request.headers['Content-Type']
    assert_error('invalid_request') { client.notifications.withdraw('', 'n1') }
    assert_error('invalid_request') { client.notifications.withdraw('ab12', '') }
  end

  def test_every_withdraw_refusal_is_a_coded_error
    expected = %w[notification_not_found not_ping_owner unsupported_room unsupported_question unsupported_handoff
                  unsupported_live_status unsupported_claim unsupported_ack unsupported_checklist unsupported_source
                  withdraw_window_closed]
    assert_equal expected, PingRoom::WITHDRAW_ERROR_CODES
    client, = client(status: 409, body: { 'code' => 'withdraw_window_closed', 'message' => 'old' })
    assert_error('withdraw_window_closed', status: 409) { client.notifications.withdraw('ab12', 'n1') }
    client, = client(status: 404, body: {})
    assert_error(nil, status: 404) { client.notifications.withdraw('ab12', 'n1') }
  end
end
