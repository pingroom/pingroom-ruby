# frozen_string_literal: true

module PingRoom
  # Error codes the API emits, by surface. Branch on Error#code (and
  # Error#status) rather than on the message. These mirror the codes the
  # TypeScript SDK exports.

  # The `agent.room` gate on every room-scoped route (HTTP 403).
  ROOM_SCOPED_ERROR_CODES = %w[room_not_granted].freeze

  # What a handoff create or read can answer.
  HANDOFF_ERROR_CODES = %w[
    feature_temporarily_unavailable
    handoff_room_unsupported
    invalid_target
    no_room_configured
    target_not_permitted
    recipient_not_ready
    idempotency_conflict
    invalid_idempotency_key
    capability_check_unavailable
    insufficient_scope
    free_limit_reached
  ].freeze

  # The coded failures of the Agent Inbox activation path.
  AGENT_INBOX_ERROR_CODES = %w[
    activation_evidence_unavailable
    no_room_configured
    activation_room_muted
    activation_delivery_unavailable
    feature_temporarily_unavailable
  ].freeze

  # The coded failures of the quick-action surface.
  QUICK_ACTION_ERROR_CODES = %w[
    quick_action_input_required
    quick_action_input_type
    action_not_configured
    pro_required
    quick_action_layout_changed
    quick_action_page_in_use
    location_trigger_owner_only
    location_trigger_inactive
  ].freeze

  # The coded refusals of the "Who's on it?" surface.
  LIVE_CLAIM_ERROR_CODES = %w[
    claim_conflict
    claim_own_request
    claim_private_rooms_only
    claim_not_found
    claim_request_invalid
    claim_must_start_running
    claim_deadline_out_of_range
  ].freeze

  # The coded refusals of Notifications#replace. A bare 404 with no code means
  # the server has replacing switched off.
  REPLACE_ERROR_CODES = %w[
    notification_not_found
    not_ping_owner
    unsupported_room
    unsupported_question
    unsupported_handoff
    unsupported_live_status
    unsupported_claim
    unsupported_ack
    unsupported_checklist
    unsupported_source
    unsupported_actions
    replace_window_closed
    replace_limit_reached
    ping_withdrawn
  ].freeze

  # The coded refusals of Notifications#withdraw.
  WITHDRAW_ERROR_CODES = %w[
    notification_not_found
    not_ping_owner
    unsupported_room
    unsupported_question
    unsupported_handoff
    unsupported_live_status
    unsupported_claim
    unsupported_ack
    unsupported_checklist
    unsupported_source
    withdraw_window_closed
  ].freeze

  # The coded refusals of room metrics.
  METRIC_ERROR_CODES = %w[metrics_limit_reached metric_not_found metric_exists].freeze

  # Codes any route can answer: `rate_limited` (429) and `feature_disabled` (403).
  COMMON_ERROR_CODES = %w[rate_limited feature_disabled].freeze

  # Request-size failures: the server's 413 and the SDK's local 5 MiB check.
  REQUEST_LIMIT_ERROR_CODES = %w[payload_too_large attachment_too_large].freeze

  # The coded refusals of a send that carries buttons (`data.actions`).
  PING_ACTION_ERROR_CODES = %w[
    ping_buttons_agents_only
    ping_buttons_unsupported_room
    ping_buttons_with_ack
    ping_buttons_require_pro
  ].freeze

  # Every code above, for callers that branch once across surfaces.
  AGENT_ERROR_CODES = (
    HANDOFF_ERROR_CODES + ROOM_SCOPED_ERROR_CODES + AGENT_INBOX_ERROR_CODES + QUICK_ACTION_ERROR_CODES +
    LIVE_CLAIM_ERROR_CODES + REPLACE_ERROR_CODES + WITHDRAW_ERROR_CODES + METRIC_ERROR_CODES +
    PING_ACTION_ERROR_CODES + REQUEST_LIMIT_ERROR_CODES + COMMON_ERROR_CODES
  ).uniq.freeze

  # Base class of every failure this SDK raises on purpose.
  #
  # #status is the HTTP status, or 0 for a client-side or network failure.
  # #code is the machine code from the response body (`code`, else `error`) or
  # a client code (`network_error`, `timeout`, `invalid_request`, ...).
  # #retry_after is the seconds to wait before retrying, from the body's
  # `retry_after` or a numeric Retry-After header. #body is the parsed response
  # body (or the raw text of a non-JSON one). Nothing here ever holds the token.
  class Error < StandardError
    attr_reader :status, :code, :retry_after, :body

    def initialize(message = nil, status: 0, code: nil, retry_after: nil, body: nil)
      super(message)
      @status = status || 0
      @code = code
      @retry_after = retry_after
      @body = body
    end

    # Build the error for a non-2xx response. `headers` is a Hash with
    # lower-case String keys.
    def self.from_response(status, body, headers = nil)
      fields = body.is_a?(Hash) ? body : {}
      code = non_empty_string(fields['code']) || non_empty_string(fields['error'])
      message = non_empty_string(fields['message']) || code || "HTTP #{status}"

      retry_after = fields['retry_after'].is_a?(Numeric) ? fields['retry_after'] : nil
      if retry_after.nil? && headers
        header = headers.find { |name, _| name.to_s.casecmp?('retry-after') }&.last.to_s.strip
        retry_after = header.to_i if header.match?(/\A\d+\z/)
      end

      new(message, status: status, code: code, retry_after: retry_after, body: body)
    end

    # A 2xx the PingRoom API never sends: a gateway's or captive portal's page,
    # or a URL that is not PingRoom's. The body is kept short, for inspection
    # only. `status` is in the message; the error's own status stays 0.
    def self.invalid_response(status, expected, body)
      new("PingRoom returned an invalid response (HTTP #{status}): expected #{expected}.",
          code: 'invalid_response', body: body.is_a?(String) ? body[0, 512] : body)
    end

    def self.non_empty_string(value)
      value.is_a?(String) && !value.empty? ? value : nil
    end
    private_class_method :non_empty_string
  end

  # A request exceeded its deadline (code `timeout`).
  class TimeoutError < Error
    def initialize(message = 'Request timed out')
      super(message, code: 'timeout')
    end
  end

  # The connection failed: DNS, TCP, TLS, a reset (code `network_error`).
  class NetworkError < Error
    def initialize(message = 'Network request failed')
      super(message, code: 'network_error')
    end
  end

  # A wait was cancelled through a Cancellation (code `cancelled`).
  class CancelledError < Error
    def initialize(message = 'Cancelled')
      super(message, code: 'cancelled')
    end
  end
end
