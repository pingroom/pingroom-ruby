# frozen_string_literal: true

require_relative 'base'

module PingRoom
  # `client.approvals`: two-option human-in-the-loop decisions.
  class Approvals < Namespace
    STATUSES = %w[pending decided expired cancelled].freeze

    # Ask the human you act for to decide; returns the pending approval.
    #
    #   question: what the human reads (required)
    #   title:    optional title
    #   options:  Strings (default: the server's approve/deny pair)
    #   ttl:      seconds until expiry
    #   idempotency_key: sent as the Idempotency-Key header; reuse it when
    #                    retrying so the human is asked once
    def request(invite_code, question:, title: UNSET, options: UNSET, correlation_id: UNSET, data: UNSET,
                ttl: UNSET, idempotency_key: UNSET)
      Guards.require_non_empty(question, 'question')
      data = Guards.normalize_json(data)
      Guards.assert_structured_data(data)
      PingActions.refuse_data(data, 'An approval')
      headers = Guards.idempotency_header(idempotency_key)
      body = Guards.drop_unset('question' => question, 'title' => title, 'options' => options,
                               'correlation_id' => correlation_id, 'data' => data, 'ttl' => ttl)
      @http.request('POST', "/api/agent/rooms/#{Guards.enc(invite_code)}/approvals", json: body, headers: headers)
    end

    def get(approval_id)
      @http.request('GET', "/api/agent/approvals/#{Guards.enc(approval_id)}")
    end

    # One long poll for the decision; returns the (possibly still pending)
    # approval. `timeout` is the hold in seconds (0-30, default 20).
    def wait(approval_id, timeout: nil)
      assert_hold(timeout)
      @http.request('GET', "/api/agent/approvals/#{Guards.enc(approval_id)}/wait",
                    query: { 'timeout' => timeout }, timeout: Polling.wait_timeout_seconds(timeout))
    end

    # Block until the human decides (or the request expires or is cancelled),
    # looping #wait under the hood, with polls started at least 2.1 s apart. A
    # response that is not this approval in a known status raises Error
    # `invalid_response`. Network failures, 429 and 5xx are retried with
    # backoff (honouring `retry_after`) and reported to `on_retry`, until
    # `cancellation` is cancelled or the outage outlasts the approval's
    # `expires_at` by 5 minutes (15 minutes of failures while no `expires_at`
    # has been read); that raises Error `unavailable`.
    #
    # `status` is `pending`, `decided`, `expired` or `cancelled`. Gate on the
    # exact approving `decision`, never on `decision != 'Hold'`.
    def wait_for_decision(approval_id, cancellation: nil, on_retry: nil)
      Guards.require_non_empty(approval_id, 'approval_id')
      assert_on_retry(on_retry)
      Polling.poll_until_settled(
        clock: @http.clock,
        poll: -> { wait(approval_id) },
        validate: ->(value) { validate_wait(value, approval_id) },
        settled: ->(approval) { approval['status'] != 'pending' },
        expires_at: ->(approval) { approval['expires_at'] },
        what: "approval #{approval_id}",
        min_interval_ms: Polling::MIN_WAIT_POLL_INTERVAL_MS,
        cancellation: cancellation, on_retry: on_retry
      )
    end

    private

    # A wait response is trusted as an outcome only when it is the approval that
    # was asked about, in a known status. A captive portal's HTML, `{}`, or
    # another approval must not read as "decided".
    def validate_wait(value, approval_id)
      status = value.is_a?(Hash) ? value['status'] : nil
      valid = value.is_a?(Hash) && same_id?(value['id'], approval_id) && status.is_a?(String) &&
              STATUSES.include?(status) &&
              value.key?('decided_at') && (value['decided_at'].nil? || value['decided_at'].is_a?(String)) &&
              # A gate acts on `decision`; a decided approval without one, or a
              # pending one already stamped decided, is not an outcome it can act on.
              !(status == 'decided' && !non_empty_string?(value['decision'])) &&
              !(status == 'pending' && !value['decided_at'].nil?)
      return value if valid

      invalid_wait_response('approval', approval_id, value, 'status')
    end
  end
end
