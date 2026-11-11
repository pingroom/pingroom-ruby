# frozen_string_literal: true

require_relative 'test_helper'

# The three blocking waits (questions.wait_for_answer, approvals.wait_for_decision,
# handoffs.wait_for_result) share one loop. Expectations come from
# sdk/test/wait-loops-retry.test.mjs, wait-loops-bound.test.mjs and
# approvals-wait.test.mjs; time is a FakeClock, so nothing really sleeps.
class WaitLoopsTest < Minitest::Test
  MINUTE = 60_000
  START = FakeClock::START

  # Records the clock time of every request. Answers come from a script (the
  # last repeats) or a block `->(number)`.
  class TimedTransport
    attr_reader :requests, :times

    def initialize(clock, steps = nil, &block)
      @clock = clock
      @steps = steps
      @block = block
      @requests = []
      @times = []
    end

    def call(request)
      @requests << request
      @times << (@clock.now_ms - START)
      answer = @block ? @block.call(@requests.size) : @steps[[@requests.size, @steps.size].min - 1]
      answer = TestSupport.response(**answer) if answer.is_a?(Hash)
      raise answer if answer.is_a?(Exception)

      answer
    end

    def gaps
      @times.each_cons(2).map { |a, b| b - a }
    end
  end

  Loop = Struct.new(:name, :path, :pending, :done, :run, :hold_query)

  LOOPS = [
    Loop.new('questions.wait_for_answer', '/api/agent/questions/q-1/wait',
             ->(expires = nil) { { 'id' => 'q-1', 'state' => 'pending', 'expires_at' => expires } },
             { 'id' => 'q-1', 'state' => 'answered', 'answer' => { 'value' => 'ship' }, 'expires_at' => nil },
             ->(client, **opts) { client.questions.wait_for_answer('q-1', **opts) }, false),
    Loop.new('approvals.wait_for_decision', '/api/agent/approvals/a-1/wait',
             ->(expires = nil) { { 'id' => 'a-1', 'status' => 'pending', 'decided_at' => nil, 'expires_at' => expires } },
             { 'id' => 'a-1', 'status' => 'decided', 'decision' => 'Ship it', 'decided_at' => '2026-11-11T10:00:00Z',
               'expires_at' => nil },
             ->(client, **opts) { client.approvals.wait_for_decision('a-1', **opts) }, false),
    Loop.new('handoffs.wait_for_result', '/api/agent/handoffs/h-1/wait',
             ->(expires = nil) { { 'id' => 'h-1', 'kind' => 'ack', 'state' => 'open', 'expires_at' => expires } },
             { 'id' => 'h-1', 'kind' => 'ack', 'state' => 'acked', 'expires_at' => nil },
             ->(client, **opts) { client.handoffs.wait_for_result('h-1', **opts) }, true)
  ].freeze

  def setup
    @clock = FakeClock.new
  end

  def setup_client(steps = nil, &)
    transport = TimedTransport.new(@clock, steps, &)
    [PingRoom::Client.new(token: TOKEN, transport: transport, clock: @clock), transport]
  end

  def iso(ms)
    PingRoom::Polling.iso_time(ms)
  end

  def each_loop(&block)
    LOOPS.each { |loop| block.call(loop) }
  end

  def test_the_answer_arrives_after_pending_polls_with_no_real_sleep
    each_loop do |l|
      client, transport = setup_client([{ body: l.pending.call }, { body: l.pending.call }, { body: l.done }])
      assert_equal l.done, l.run.call(client), l.name
      assert_equal 3, transport.requests.size, l.name
      assert_equal [2100, 2100], transport.gaps, "#{l.name}: pending polls start at least 2.1 s apart"
      assert_equal [2100, 2100], @clock.sleeps, l.name
      @clock = FakeClock.new
    end
  end

  def test_a_terminal_answer_returns_at_once_without_the_poll_interval
    each_loop do |l|
      client, = setup_client([{ body: l.done }])
      assert_equal l.done, l.run.call(client)
      assert_empty @clock.sleeps, l.name
      @clock = FakeClock.new
    end
  end

  def test_the_request_asks_the_server_to_hold_and_extends_its_deadline
    each_loop do |l|
      client, transport = setup_client([{ body: l.done }])
      l.run.call(client)
      request = transport.requests.first
      assert_equal 'GET', request.http_method
      assert_equal l.path, path_of(request), l.name
      assert_equal 30, request.timeout, "#{l.name}: no hold asked for, so 20 s plus a 10 s buffer"
      assert_equal({}, query_of(request), l.name)
      @clock = FakeClock.new
    end
  end

  def test_handoffs_pass_their_hold_to_every_poll
    client, transport = setup_client([{ body: LOOPS[2].pending.call }, { body: LOOPS[2].done }])
    client.handoffs.wait_for_result('h-1', timeout: 0)
    assert_equal [{ 'timeout' => '0' }, { 'timeout' => '0' }], transport.requests.map { |r| query_of(r) }
    assert_equal [10, 10], transport.requests.map(&:timeout)
    assert_equal [2100], transport.gaps, 'timeout: 0 cannot burn the 30-per-minute wait throttle'
  end

  def test_a_429_is_retried_after_retry_after_from_the_header_or_the_body
    each_loop do |l|
      [
        [{ status: 429, body: { 'code' => 'rate_limited' }, headers: { 'Retry-After' => '1' } }, 2100],
        [{ status: 429, body: { 'code' => 'rate_limited' }, headers: { 'Retry-After' => '3' } }, 3000],
        [{ status: 429, body: { 'code' => 'rate_limited', 'retry_after' => 3 } }, 3000],
        [{ status: 429, body: { 'code' => 'rate_limited', 'retry_after' => 9 }, headers: { 'Retry-After' => '1' } }, 9000]
      ].each do |failure, gap|
        @clock = FakeClock.new
        client, transport = setup_client([failure, { body: l.done }])
        assert_equal l.done, l.run.call(client)
        assert_equal [gap], transport.gaps, "#{l.name} #{failure[:headers]} #{failure[:body]}"
      end
    end
  end

  def test_a_5xx_and_a_dropped_connection_are_retried_with_backoff
    each_loop do |l|
      [{ status: 503, body: '<html>Service Unavailable</html>' }, IOError.new('fetch failed'),
       PingRoom::TimeoutError.new].each do |failure|
        @clock = FakeClock.new
        client, transport = setup_client([failure, { body: l.done }])
        assert_equal l.done, l.run.call(client)
        assert_equal [2100], transport.gaps, l.name
      end
    end
  end

  def test_backoff_doubles_to_a_30_second_cap
    each_loop do |l|
      @clock = FakeClock.new
      client, transport = setup_client do |n|
        n <= 9 ? { status: 503, body: {} } : { body: l.done }
      end
      l.run.call(client)
      assert_equal [2100, 2100, 4000, 8000, 16_000, 30_000, 30_000, 30_000, 30_000], transport.gaps, l.name
    end
  end

  def test_a_permanent_failure_is_raised_at_once
    each_loop do |l|
      [401, 403, 404, 422].each do |status|
        @clock = FakeClock.new
        client, transport = setup_client([{ status: status, body: { 'message' => "HTTP #{status}" } }])
        assert_error(nil, status: status) { l.run.call(client) }
        assert_equal 1, transport.requests.size, "#{l.name} #{status}"
      end
    end
  end

  def test_a_malformed_2xx_is_never_returned_as_an_outcome
    each_loop do |l|
      ['<html>Please sign in</html>', '{}', '[]', 'null', '"x"', '{"id":"other","state":"answered","status":"decided"}',
       '{"state":"weird","status":"weird"}'].each do |body|
        @clock = FakeClock.new
        client, transport = setup_client([{ body: body }])
        error = assert_error('invalid_response') { l.run.call(client) }
        assert_equal 1, transport.requests.size, "#{l.name} #{body}"
        assert_match(/invalid/, error.message)
      end
    end
  end

  def test_the_id_comparison_ignores_case
    client, = setup_client([{ body: LOOPS[0].done.merge('id' => 'Q-1') }])
    assert_equal 'answered', LOOPS[0].run.call(client)['state']
  end

  def test_an_approval_needs_a_decision_when_decided_and_no_decided_at_when_pending
    done = LOOPS[1].done
    [done.merge('decision' => nil), done.merge('decision' => ''), LOOPS[1].pending.call.merge('decided_at' => 'x'),
     done.except('decided_at')].each do |body|
      client, = setup_client([{ body: body }])
      assert_error('invalid_response') { LOOPS[1].run.call(client) }
    end
  end

  def test_cancellation_during_a_backoff_raises_the_reason_without_another_request
    each_loop do |l|
      @clock = FakeClock.new
      client, transport = setup_client([{ status: 503, body: {} }])
      cancel = PingRoom::Cancellation.new
      reason = RuntimeError.new('caller stopped waiting')
      @clock.at(START + 100) { cancel.cancel(reason) }
      error = error_for(RuntimeError) { l.run.call(client, cancellation: cancel) }
      assert_same reason, error
      assert_equal 1, transport.requests.size, l.name
    end
  end

  def test_cancellation_without_a_reason_raises_cancelled_error
    client, = setup_client([{ body: LOOPS[0].pending.call }])
    cancel = PingRoom::Cancellation.new
    @clock.at(START + 1000) { cancel.cancel }
    error = assert_error('cancelled') { LOOPS[0].run.call(client, cancellation: cancel) }
    assert_instance_of PingRoom::CancelledError, error
  end

  def test_an_already_cancelled_wait_sends_nothing
    each_loop do |l|
      client, transport = setup_client([{ body: l.done }])
      cancel = PingRoom::Cancellation.new
      cancel.cancel
      assert_error('cancelled') { l.run.call(client, cancellation: cancel) }
      assert_empty transport.requests
    end
  end

  def test_without_a_cancellation_15_minutes_of_unbroken_failures_ends_the_wait
    each_loop do |l|
      @clock = FakeClock.new
      client, transport = setup_client([{ status: 503, body: {} }])
      error = assert_error('unavailable') { l.run.call(client) }
      assert_instance_of PingRoom::Error, error
      assert_equal 0, error.status
      assert_equal 503, error.cause.status
      assert_match(/since #{Regexp.escape(iso(START))} \(HTTP 503\); stopped waiting for/, error.message)
      elapsed = @clock.now_ms - START
      assert_operator elapsed, :>=, 15 * MINUTE
      assert_operator elapsed, :<=, (15 * MINUTE) + 2000
      assert_operator transport.requests.size, :>, 20
    end
  end

  def test_the_wait_gives_up_at_the_last_seen_expires_at_plus_five_minutes
    each_loop do |l|
      @clock = FakeClock.new
      expires = START + (30 * MINUTE)
      client, = setup_client { |n| n == 1 ? { body: l.pending.call(iso(expires)) } : { status: 503, body: {} } }
      assert_error('unavailable') { l.run.call(client) }
      assert_operator @clock.now_ms, :>=, expires + (5 * MINUTE)
      assert_operator @clock.now_ms, :<=, expires + (5 * MINUTE) + 2000
    end
  end

  def test_an_expiry_soon_gives_up_before_the_15_minute_cap_and_names_the_network_error
    each_loop do |l|
      @clock = FakeClock.new
      expires = START + MINUTE
      client, = setup_client { |n| n == 1 ? { body: l.pending.call(iso(expires)) } : IOError.new('fetch failed') }
      error = assert_error('unavailable') { l.run.call(client) }
      assert_equal 'network_error', error.cause.code
      assert_match(/\(network_error\)/, error.message)
      assert_operator @clock.now_ms, :>=, expires + (5 * MINUTE)
      assert_operator @clock.now_ms, :<=, expires + (5 * MINUTE) + 2000
    end
  end

  def test_the_outage_clock_restarts_after_a_valid_response
    each_loop do |l|
      @clock = FakeClock.new
      client, = setup_client do |_n|
        elapsed = @clock.now_ms - START
        if elapsed < 10 * MINUTE then { status: 503, body: {} }
        elsif elapsed < (10 * MINUTE) + 40_000 then { body: l.pending.call }
        elsif elapsed < (20 * MINUTE) + 40_000 then { status: 503, body: {} }
        else { body: l.done }
        end
      end
      assert_equal l.done, l.run.call(client), l.name
    end
  end

  def test_the_wait_stops_at_the_outage_deadline_without_an_early_retry
    each_loop do |l|
      @clock = FakeClock.new
      deadline = START + 2500
      expiry = iso(deadline - PingRoom::Polling::WAIT_EXPIRY_GRACE_MS)
      client, transport = setup_client { |n| n == 1 ? { body: l.pending.call(expiry) } : { status: 503, body: {} } }
      assert_error('unavailable') { l.run.call(client) }
      assert_equal deadline, @clock.now_ms
      assert_equal [0, 2100], transport.times, l.name
    end
  end

  def test_the_wait_retries_at_the_outage_deadline_when_the_full_interval_fits
    each_loop do |l|
      @clock = FakeClock.new
      deadline = START + 4200
      expiry = iso(deadline - PingRoom::Polling::WAIT_EXPIRY_GRACE_MS)
      client, transport = setup_client { |n| n == 1 ? { body: l.pending.call(expiry) } : { status: 503, body: {} } }
      assert_error('unavailable') { l.run.call(client) }
      assert_equal deadline, @clock.now_ms
      assert_equal [0, 2100, 4200], transport.times, l.name
    end
  end

  def test_cancellation_while_waiting_out_the_outage_budget_keeps_the_reason
    each_loop do |l|
      @clock = FakeClock.new
      expiry = iso(START + 2500 - PingRoom::Polling::WAIT_EXPIRY_GRACE_MS)
      client, transport = setup_client { |n| n == 1 ? { body: l.pending.call(expiry) } : { status: 503, body: {} } }
      cancel = PingRoom::Cancellation.new
      reason = RuntimeError.new('caller stopped before the outage deadline')
      @clock.at(START + 2300) { cancel.cancel(reason) }
      assert_same reason, error_for(RuntimeError) { l.run.call(client, cancellation: cancel) }
      assert_equal START + 2300, @clock.now_ms
      assert_equal [0, 2100], transport.times
    end
  end

  def test_on_retry_sees_each_failure_with_its_attempt_number
    each_loop do |l|
      @clock = FakeClock.new
      client, = setup_client { |n| n <= 3 ? { status: 503, body: {} } : { body: l.done } }
      seen = []
      l.run.call(client, on_retry: ->(error, attempt) { seen << [error.status, attempt] })
      assert_equal [[503, 1], [503, 2], [503, 3]], seen, l.name
    end
  end

  def test_an_error_raised_by_on_retry_ends_the_wait
    each_loop do |l|
      @clock = FakeClock.new
      client, transport = setup_client([{ status: 503, body: {} }])
      boom = RuntimeError.new('stop')
      assert_same boom, error_for(RuntimeError) { l.run.call(client, on_retry: ->(*) { raise boom }) }
      assert_equal 1, transport.requests.size
    end
  end

  def test_on_retry_must_be_callable_before_anything_is_sent
    each_loop do |l|
      client, transport = setup_client([{ body: l.done }])
      assert_error('invalid_request') { l.run.call(client, on_retry: 'nope') }
      assert_empty transport.requests
    end
  end

  def test_polls_stay_below_30_a_minute_across_alternating_failures_and_pending_answers
    each_loop do |l|
      @clock = FakeClock.new
      client, transport = setup_client { |n| n.odd? ? { status: 503, body: {} } : { body: l.pending.call } }
      cancel = PingRoom::Cancellation.new
      @clock.at(START + 60_000) { cancel.cancel }
      assert_error('cancelled') { l.run.call(client, cancellation: cancel) }
      assert_equal 29, transport.requests.size, l.name
      assert(transport.gaps.all? { |gap| gap == 2100 })
    end
  end

  def test_the_loop_validates_its_id_argument
    client, = setup_client([{ body: {} }])
    assert_error('invalid_request') { client.questions.wait_for_answer('') }
    assert_error('invalid_request') { client.approvals.wait_for_decision(' ') }
    assert_error('invalid_request') { client.handoffs.wait_for_result('') }
  end
end
