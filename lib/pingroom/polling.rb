# frozen_string_literal: true

require 'time'
require_relative 'errors'

module PingRoom
  # The timing the wait loops share, and the loop itself. These are the same
  # numbers as the TypeScript SDK and the CLI.
  module Polling
    # Extra wall-clock allowance over the server's hold window for a long-poll
    # call, in seconds, and the hold the server uses when none is asked for.
    LONG_POLL_BUFFER_SECONDS = 10
    DEFAULT_WAIT_SECONDS = 20

    # Minimum spacing between the starts of two polls, in ms. The wait routes
    # are throttled at 30 requests a minute per human; 2100 ms keeps one loop
    # under that even when the server answers at once.
    MIN_HANDOFF_POLL_INTERVAL_MS = 2100
    MIN_LISTEN_POLL_INTERVAL_MS = MIN_HANDOFF_POLL_INTERVAL_MS
    MIN_WAIT_POLL_INTERVAL_MS = MIN_HANDOFF_POLL_INTERVAL_MS

    # First retry delay after a transient failure, in ms.
    TRANSIENT_BACKOFF_BASE_MS = 1000
    # The smallest backoff base, whatever a caller asks for, so a persistent
    # failure never retries in a tight loop.
    MIN_TRANSIENT_BACKOFF_MS = 250
    # Ceiling on the exponential backoff (a server Retry-After may ask for longer).
    TRANSIENT_BACKOFF_CAP_MS = 30_000
    # How long past the last-seen `expires_at` a wait keeps retrying an
    # unreachable API, and the bound on an unbroken outage while no response
    # has carried `expires_at`.
    WAIT_EXPIRY_GRACE_MS = 5 * 60_000
    WAIT_UNKNOWN_EXPIRY_OUTAGE_MS = 15 * 60_000
    # No delay is longer than this (the largest timer a JavaScript runtime
    # accepts, about 24.8 days), so a huge Retry-After cannot park a loop.
    MAX_DELAY_MS = 2_147_483_647

    module_function

    # Seconds an HTTP request for a long poll may take: the hold plus a buffer.
    def wait_timeout_seconds(hold_seconds)
      (hold_seconds.nil? ? DEFAULT_WAIT_SECONDS : hold_seconds) + LONG_POLL_BUFFER_SECONDS
    end

    # A failure a read loop may retry: a dropped connection, a request
    # deadline, a 429 (each wait route has its own 30/min bucket per human), or
    # a 5xx. Everything else (401/403/404/422, a refused redirect, a malformed
    # response) is permanent and must surface to the caller.
    def transient?(error)
      error.is_a?(Error) &&
        (error.code == 'network_error' || error.code == 'timeout' || error.status == 429 || error.status >= 500)
    end

    # Delay before retrying after the `failures`-th consecutive transient
    # failure, in ms: exponential from `base_ms`, capped at 30 s. A server
    # `retry_after` replaces the exponential step, but is never waited for less
    # than the base. A base below MIN_TRANSIENT_BACKOFF_MS is raised to it.
    def transient_delay_ms(error, failures, base_ms = TRANSIENT_BACKOFF_BASE_MS)
      requested = base_ms.is_a?(Numeric) && base_ms.to_f.finite? && base_ms >= 0 ? base_ms : TRANSIENT_BACKOFF_BASE_MS
      base = [MIN_TRANSIENT_BACKOFF_MS, requested].max
      retry_after = error.retry_after
      if retry_after.is_a?(Numeric) && retry_after.to_f.finite? && retry_after >= 0
        return [retry_after * 1000, base].max.clamp(..MAX_DELAY_MS)
      end

      step = (failures - 1).clamp(0, 30)
      [MAX_DELAY_MS, [base, TRANSIENT_BACKOFF_CAP_MS].max, base * (2**step)].min
    end

    def time_of(value)
      return nil unless value.is_a?(String)

      begin
        (Time.iso8601(value).to_f * 1000).floor
      rescue ArgumentError
        begin
          (Time.parse(value).to_f * 1000).floor
        rescue ArgumentError
          nil
        end
      end
    end

    def iso_time(ms)
      Time.at(ms / 1000.0).utc.strftime('%Y-%m-%dT%H:%M:%S.%LZ')
    end

    def unavailable_error(last, since_ms, what)
      reason = last.status.positive? ? "HTTP #{last.status}" : (last.code || 'network error')
      Error.new("PingRoom unavailable since #{iso_time(since_ms)} (#{reason}); stopped waiting for #{what}.",
                code: 'unavailable')
    end

    # The shared human-in-the-loop wait loop. Polls until a validated response
    # is terminal; retries transient failures with backoff; raises the
    # cancellation's reason once it is cancelled. A response that fails
    # validation is never returned as an outcome.
    #
    # The retries are bounded even without a cancellation. Once only failures
    # have come back since the last valid response, and the last-seen
    # `expires_at` plus WAIT_EXPIRY_GRACE_MS has passed (or, before any
    # `expires_at` was seen, after WAIT_UNKNOWN_EXPIRY_OUTAGE_MS of unbroken
    # failures), the wait raises Error `unavailable`, with the last failure as
    # its #cause.
    #
    #   poll:        -> { one bounded long poll }
    #   validate:    ->(value) { checked value, or raise code: 'invalid_response' }
    #   settled:     ->(value) { true once it is terminal }
    #   expires_at:  ->(value) { an ISO time (or nil), bounding an outage }
    #   on_retry:    ->(error, attempt) { called before each retry }
    def poll_until_settled(clock:, poll:, validate:, settled:, what:, cancellation: nil, min_interval_ms: 0,
                           expires_at: nil, on_retry: nil)
      failures = 0
      failing_since = nil
      deadline = nil # expires_at plus grace, from the last valid response that carried one
      loop do
        cancellation&.raise_if_cancelled!
        started_at = clock.now_ms
        begin
          value = validate.call(poll.call)
        rescue StandardError => e
          cancellation&.raise_if_cancelled!
          raise unless transient?(e)

          failures += 1
          failing_since ||= clock.now_ms
          remaining = (deadline || (failing_since + WAIT_UNKNOWN_EXPIRY_OUTAGE_MS)) - clock.now_ms
          raise unavailable_error(e, failing_since, what), cause: e if remaining <= 0

          on_retry&.call(e, failures)
          # A fast failure still consumes a poll. Keep retries spaced even when a
          # pending response between failures resets the exponential backoff.
          delay = [transient_delay_ms(e, failures), min_interval_ms - (clock.now_ms - started_at)].max
          # Do not retry earlier than the interval or Retry-After just to fit
          # the outage bound. Wait out the budget, then stop without another
          # request.
          if delay > remaining
            clock.sleep(remaining / 1000.0, cancellation)
            cancellation&.raise_if_cancelled!
            raise unavailable_error(e, failing_since, what), cause: e
          end
          clock.sleep(delay / 1000.0, cancellation)
          next
        end
        failures = 0
        failing_since = nil
        expiry = expires_at ? time_of(expires_at.call(value)) : nil
        deadline = expiry + WAIT_EXPIRY_GRACE_MS unless expiry.nil?
        return value if settled.call(value)

        # An injected transport can answer pending polls immediately. Sleep
        # between them so cancellation and deadlines can run.
        clock.sleep([0, min_interval_ms - (clock.now_ms - started_at)].max / 1000.0, cancellation)
      end
    end
  end
end
