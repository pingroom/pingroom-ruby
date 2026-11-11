# frozen_string_literal: true

require_relative 'base'

module PingRoom
  # `client.questions`: Questions and polls in a room. The general
  # human-in-the-loop primitive: ask a human a question with 2-4 options (or a
  # short typed answer) and block until they tap an answer. An approval is the
  # two-option case; reach for questions when you need more choices, a typed
  # reply, or room-scope answering.
  class Questions < Namespace
    STATES = %w[pending answered expired cancelled].freeze

    # Ask a Question in a room; returns the pending Question (id and computed
    # expiry). Pass `resolution_policy: 'all'` to poll the room: everyone asked
    # votes once, and `results` carries the tally on every read.
    #
    #   prompt:           the question (required, at most 500 characters)
    #   context:          a secondary line, such as a build number (at most 40)
    #   options:          2-4 options: Strings, or Hashes with `value`, `label`, `style`
    #   text_input:       a Hash (`placeholder`, `max_length`) inviting a typed answer
    #   responder_scope:  'direct' (default) or 'room'
    #   resolution_policy: 'first' (default) or 'all' (a poll)
    #   target_user_id:   for `direct` scope, a specific room member
    #   ttl:              seconds until expiry (the server clamps to 30-86400)
    #   attachment_ids:   ids from client.attachments.upload (at most 4)
    #   idempotency_key:  sent as the Idempotency-Key header; reuse it when
    #                     retrying so the human is asked once
    def ask(invite_code, prompt:, context: UNSET, options: UNSET, text_input: UNSET, responder_scope: UNSET,
            resolution_policy: UNSET, target_user_id: UNSET, ttl: UNSET, data: UNSET, correlation_id: UNSET,
            reply_to: UNSET, attachment_ids: UNSET, idempotency_key: UNSET)
      Guards.require_non_empty(prompt, 'prompt')
      data = Guards.normalize_json(data)
      Guards.assert_structured_data(data)
      PingActions.refuse_data(data, 'A Question')
      assert_poll_shape(resolution_policy, responder_scope, target_user_id, text_input)
      headers = Guards.idempotency_header(idempotency_key)
      body = Guards.drop_unset(
        'prompt' => prompt, 'context' => context, 'options' => options, 'text_input' => text_input,
        'responder_scope' => responder_scope, 'resolution_policy' => resolution_policy,
        'target_user_id' => target_user_id, 'ttl' => ttl, 'data' => data, 'correlation_id' => correlation_id,
        'reply_to' => reply_to, 'attachment_ids' => attachment_ids
      )
      @http.request('POST', "/api/agent/rooms/#{Guards.enc(invite_code)}/questions", json: body, headers: headers)
    end

    # A Question's current state.
    def get(question_id)
      @http.request('GET', "/api/agent/questions/#{Guards.enc(question_id)}")
    end

    # One long poll for the answer; returns the (possibly still pending)
    # Question. `timeout` is the hold in seconds (0-30, default 20).
    def wait(question_id, timeout: nil)
      assert_hold(timeout)
      @http.request('GET', "/api/agent/questions/#{Guards.enc(question_id)}/wait",
                    query: { 'timeout' => timeout }, timeout: Polling.wait_timeout_seconds(timeout))
    end

    # Block until the human answers (or the Question expires or is cancelled),
    # looping #wait under the hood. Returns the resolved Question: inspect
    # `state` and `answer['value']` to branch. A poll returns once it closes;
    # its `answer` is the leading option, or nil on a tie, and `results` holds
    # the tally.
    #
    # Polls start at least 2.1 s apart. A response that is not this Question in
    # a known state raises Error `invalid_response`. Network failures, 429 and
    # 5xx are retried with backoff (honouring `retry_after`) and reported to
    # `on_retry` until `cancellation` is cancelled or the outage outlasts the
    # Question's `expires_at` by 5 minutes (15 minutes of failures while no
    # `expires_at` has been read); that raises Error `unavailable`.
    #
    #   on_retry: ->(error, attempt) { ... }   attempt counts consecutive failures from 1
    def wait_for_answer(question_id, cancellation: nil, on_retry: nil)
      Guards.require_non_empty(question_id, 'question_id')
      assert_on_retry(on_retry)
      Polling.poll_until_settled(
        clock: @http.clock,
        poll: -> { wait(question_id) },
        validate: ->(value) { validate_wait(value, question_id) },
        settled: ->(question) { question['state'] != 'pending' },
        expires_at: ->(question) { question['expires_at'] },
        what: "question #{question_id}",
        min_interval_ms: Polling::MIN_WAIT_POLL_INTERVAL_MS,
        cancellation: cancellation, on_retry: on_retry
      )
    end

    # The asker's Questions (an Array), optionally filtered by `state`
    # ('pending', 'answered', 'expired', 'cancelled' or 'all').
    def list(state: nil)
      result = @http.request('GET', '/api/agent/questions', query: { 'state' => state })
      raise Error.new('PingRoom returned an invalid questions list.', code: 'invalid_response') unless result.is_a?(Hash)

      result['questions'] || []
    end

    # Withdraw a still-pending Question (409 if it already resolved).
    def cancel(question_id)
      @http.request('POST', "/api/agent/questions/#{Guards.enc(question_id)}/cancel", json: {})
    end

    private

    def validate_wait(value, question_id)
      state = value.is_a?(Hash) ? value['state'] : nil
      if value.is_a?(Hash) && same_id?(value['id'], question_id) && state.is_a?(String) && STATES.include?(state)
        return value
      end

      invalid_wait_response('question', question_id, value, 'state')
    end

    # A poll asks the whole room and counts option votes, so the server refuses
    # it (422 on `resolution_policy`) alongside a direct scope, a named target,
    # or a typed answer. Fail before the request instead.
    def assert_poll_shape(resolution_policy, responder_scope, target_user_id, text_input)
      return unless resolution_policy == 'all'

      named_target = !UNSET.equal?(target_user_id) && !target_user_id.nil? && target_user_id != ''
      typed_answer = !UNSET.equal?(text_input) && !text_input.nil?
      return unless responder_scope == 'direct' || named_target || typed_answer

      raise Error.new(
        "A poll (`resolution_policy: 'all'`) asks the whole room with options only; it cannot use " \
        "`responder_scope: 'direct'`, `target_user_id`, or `text_input`.",
        code: 'invalid_request'
      )
    end
  end
end
