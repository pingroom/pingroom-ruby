# frozen_string_literal: true

require_relative 'test_helper'

# Expectations come from the listen tests in sdk/test/client-hardening.test.mjs
# and notifications.test.mjs. Time is a FakeClock.
class ListenTest < Minitest::Test
  START = FakeClock::START

  def setup
    @clock = FakeClock.new
  end

  def ping(id)
    { 'id' => id, 'message' => id, 'created_at' => 'now', 'action_number' => nil, 'action_icon' => nil,
      'trigger_source' => nil }
  end

  # Steps are answers used in order (the last repeats); records request times.
  def scripted(steps)
    times = []
    requests = []
    transport = lambda do |request|
      requests << request
      times << (@clock.now_ms - START)
      step = steps[[requests.size, steps.size].min - 1]
      raise step[:throws] if step[:throws]

      TestSupport.response(status: step[:status] || 200, body: step[:body] || {}, headers: step[:headers] || {})
    end
    [PingRoom::Client.new(token: TOKEN, transport: transport, clock: @clock), requests, times]
  end

  def gaps(times)
    times.each_cons(2).map { |a, b| b - a }
  end

  def test_listen_reads_the_head_first_then_polls_forward_and_yields_each_ping
    client, requests, = scripted([
                                   { body: { 'notifications' => [], 'cursor' => 'c0' } },
                                   { body: { 'notifications' => [ping('a')], 'cursor' => 'c1' } },
                                   { body: { 'notifications' => [ping('b')], 'cursor' => 'c2' } }
                                 ])
    got = []
    client.notifications.listen { |n| got << n['id']; break if got.size >= 2 }
    assert_equal %w[a b], got
    assert_equal({ 'timeout' => '0' }, query_of(requests[0]), 'the head read is an immediate answer')
    assert_equal({ 'after' => 'c0' }, query_of(requests[1]))
    assert_equal({ 'after' => 'c1' }, query_of(requests[2]))
  end

  def test_listen_with_a_cursor_skips_the_head_read_and_passes_the_options
    client, requests, = scripted([{ body: { 'notifications' => [ping('a')], 'cursor' => 'c1' } }])
    client.notifications.listen(after: 'c0', timeout: 5, limit: 10, tag: 'deploy') { break }
    assert_equal({ 'after' => 'c0', 'timeout' => '5', 'limit' => '10', 'tag' => 'deploy' }, query_of(requests[0]))
    assert_equal 15, requests[0].timeout
  end

  def test_listen_without_a_block_is_an_enumerator
    client, = scripted([{ body: { 'notifications' => [ping('a'), ping('b')], 'cursor' => 'c1' } }])
    assert_equal %w[a b], client.notifications.listen(after: 'c0').first(2).map { |n| n['id'] }
  end

  def test_listen_stops_quietly_when_cancelled
    client, requests, = scripted([{ body: { 'notifications' => [], 'cursor' => 'c0' } }])
    cancel = PingRoom::Cancellation.new
    @clock.at(START + 10_000) { cancel.cancel }
    assert_nil client.notifications.listen(after: 'c0', timeout: 0, cancellation: cancel) { flunk 'nothing to yield' }
    assert_equal START + 10_000, @clock.now_ms
    assert_operator requests.size, :>=, 4
  end

  def test_listen_ends_by_raising_a_401_even_with_on_error
    client, requests, = scripted([{ status: 401, body: { 'message' => 'Unauthenticated.' } }])
    handled = []
    assert_error(nil, status: 401) do
      client.notifications.listen(after: 'c0', backoff_ms: 1, on_error: ->(e) { handled << e }) { flunk }
    end
    assert_equal 1, requests.size
    assert_empty handled
  end

  def test_listen_passes_only_transient_failures_to_on_error_backs_off_and_keeps_delivering
    client, requests, times = scripted([
                                         { status: 503, body: {} }, { throws: IOError.new('fetch failed') },
                                         { body: { 'notifications' => [ping('a')], 'cursor' => 'c1' } }
                                       ])
    handled = []
    got = []
    client.notifications.listen(after: 'c0', backoff_ms: 400, on_error: ->(e) { handled << [e.status, e.code] }) do |n|
      got << n['id']
      break
    end
    assert_equal ['a'], got
    assert_equal [[503, nil], [0, 'network_error']], handled
    assert_equal [2100, 2100], gaps(times), 'the 400/800 ms backoff steps respect the poll interval'
    assert_equal 3, requests.size
  end

  def test_listen_waits_out_a_retry_after_longer_than_the_poll_interval
    client, _requests, times = scripted([
                                          { status: 429, body: { 'code' => 'rate_limited', 'message' => 'Too Many Attempts.', 'retry_after' => 3 } },
                                          { body: { 'notifications' => [ping('b')], 'cursor' => 'c2' } }
                                        ])
    got = []
    client.notifications.listen(after: 'c0', backoff_ms: 1) { |n| got << n['id']; break }
    assert_equal ['b'], got
    assert_equal [3000], gaps(times)
  end

  def test_listen_honours_the_retry_after_header_too
    client, _requests, times = scripted([
                                          { status: 429, body: {}, headers: { 'Retry-After' => '4' } },
                                          { body: { 'notifications' => [ping('b')], 'cursor' => 'c2' } }
                                        ])
    client.notifications.listen(after: 'c0') { break }
    assert_equal [4000], gaps(times)
  end

  def test_listen_retries_a_transient_failure_of_its_first_head_read
    client, requests, = scripted([
                                   { status: 502, body: {} },
                                   { body: { 'notifications' => [], 'cursor' => 'head' } },
                                   { body: { 'notifications' => [ping('c')], 'cursor' => 'c3' } }
                                 ])
    got = []
    client.notifications.listen { |n| got << n['id']; break }
    assert_equal ['c'], got
    assert_equal({ 'timeout' => '0' }, query_of(requests[1]))
    assert_equal({ 'after' => 'head' }, query_of(requests[2]))
  end

  def test_small_backoff_values_all_behave_alike_and_double_to_a_30_second_cap
    [0, 1, 40, 250].each do |backoff_ms|
      @clock = FakeClock.new
      client, _requests, times = scripted([{ status: 503, body: {} }])
      cancel = PingRoom::Cancellation.new
      @clock.at(START + 100_000) { cancel.cancel }
      client.notifications.listen(after: 'c0', cancellation: cancel, backoff_ms: backoff_ms) { flunk }
      assert_equal [2100, 2100, 2100, 2100, 4000, 8000, 16_000, 30_000, 30_000], gaps(times), "backoff_ms #{backoff_ms}"
    end
  end

  def test_a_backoff_above_the_poll_interval_is_kept_and_still_capped_at_30_seconds
    client, _requests, times = scripted([{ status: 503, body: {} }])
    cancel = PingRoom::Cancellation.new
    @clock.at(START + 100_000) { cancel.cancel }
    client.notifications.listen(after: 'c0', cancellation: cancel, backoff_ms: 5000) { flunk }
    assert_equal [5000, 10_000, 20_000, 30_000, 30_000], gaps(times)
  end

  def test_cancelling_during_the_retry_interval_ends_it_quietly
    client, requests, = scripted([{ status: 503, body: {} }])
    cancel = PingRoom::Cancellation.new
    @clock.at(START + 1500) { cancel.cancel }
    client.notifications.listen(after: 'c0', cancellation: cancel, backoff_ms: 0) { flunk }
    assert_equal START + 1500, @clock.now_ms
    assert_equal 1, requests.size
  end

  def test_listen_stays_below_30_polls_a_minute_across_failures_and_empty_answers
    steps = Array.new(60) { |i| i.even? ? { status: 503, body: {} } : { body: { 'notifications' => [], 'cursor' => 'c0' } } }
    client, requests, times = scripted(steps)
    cancel = PingRoom::Cancellation.new
    @clock.at(START + 60_000) { cancel.cancel }
    client.notifications.listen(after: 'c0', timeout: 0, cancellation: cancel) { flunk }
    assert_equal START + 60_000, @clock.now_ms
    assert_equal 29, requests.size
    assert(gaps(times).all? { |gap| gap == 2100 })
  end

  def test_listen_with_timeout_zero_does_not_spin_when_the_server_answers_at_once
    client, requests, = scripted([{ body: { 'notifications' => [], 'cursor' => 'c0' } }])
    cancel = PingRoom::Cancellation.new
    @clock.at(START + 300) { cancel.cancel }
    client.notifications.listen(after: 'c0', timeout: 0, cancellation: cancel) { flunk }
    assert_equal 1, requests.size
  end

  def test_empty_polls_start_2100_ms_apart_and_a_non_empty_batch_is_followed_at_once
    client, requests, times = scripted([
                                         { body: { 'notifications' => [ping('a')], 'cursor' => 'c1' } },
                                         { body: { 'notifications' => [], 'cursor' => 'c1' } },
                                         { body: { 'notifications' => [], 'cursor' => 'c1' } }
                                       ])
    cancel = PingRoom::Cancellation.new
    @clock.at(START + 4300) { cancel.cancel }
    got = []
    client.notifications.listen(after: 'c0', timeout: 0, cancellation: cancel) { |n| got << n['id'] }
    assert_equal ['a'], got
    assert_equal [0, 0, 2100, 4200], times
    assert_equal 4, requests.size
  end

  def test_a_2xx_that_is_not_a_wait_answer_is_invalid_response
    [
      { body: '<html>Please sign in to the hotspot</html>' }, { body: {} },
      { body: { 'notifications' => 'none', 'cursor' => 'c1' } }, { body: { 'notifications' => [nil], 'cursor' => 'c1' } },
      { body: { 'notifications' => [], 'cursor' => 7 } }, { body: { 'notifications' => [], 'cursor' => nil } }
    ].each do |step|
      client, requests, = scripted([step])
      assert_error('invalid_response', status: 0) { client.notifications.listen(after: 'c0') { flunk } }
      assert_equal 1, requests.size
    end
    # The head read exists to obtain a cursor: one without it is invalid.
    client, = scripted([{ body: { 'notifications' => [] } }])
    assert_error('invalid_response') { client.notifications.listen { flunk } }
  end

  def test_a_missing_cursor_on_a_forward_poll_keeps_the_old_one
    client, requests, = scripted([
                                   { body: { 'notifications' => [ping('a')] } }, { body: { 'notifications' => [ping('b')], 'cursor' => 'c2' } }
                                 ])
    got = []
    client.notifications.listen(after: 'c0') { |n| got << n['id']; break if got.size == 2 }
    assert_equal %w[a b], got
    assert_equal({ 'after' => 'c0' }, query_of(requests[1]))
  end

  def test_listen_validates_its_arguments_before_polling
    client, requests, = scripted([{ body: {} }])
    assert_error('invalid_request') { client.notifications.listen(tag: '-bad') { flunk } }
    assert_empty requests
  end
end
