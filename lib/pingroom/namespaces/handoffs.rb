# frozen_string_literal: true

require_relative 'base'

module PingRoom
  # `client.handoffs`: the direct, private agent-to-human loop. Always DIRECT
  # (exactly one human) and PRIVATE (no other room member can read it). Backed
  # by the ack and question primitives, so its `state` space is their union,
  # kept distinct per `kind`. A negative answer to a question handoff (such as
  # `hold`) is a successful `answered` result, not an error.
  #
  #   task   = client.handoffs.request_ack(prompt: 'Deploy is queued. Ack to proceed.', idempotency_key: 'deploy-1')
  #   result = client.handoffs.wait_for_result(task['id'])
  #
  #   q = client.handoffs.ask(prompt: 'Ship or hold?', options: %w[deploy hold], idempotency_key: 'ship-1')
  class Handoffs < Namespace
    STATES = %w[open acked pending answered expired cancelled].freeze
    TERMINAL_STATES = %w[acked answered expired cancelled].freeze

    # Ask a human to acknowledge (an `ack` handoff). Resolves on the first
    # acknowledgement.
    #
    #   prompt:          what the human reads (required, at most 500 characters)
    #   target:          'me', the bound human (the default); any other id is
    #                    refused by the server with 403 `target_not_permitted`
    #   expires_in:      seconds until expiry (the server clamps to 120-86400, default 900)
    #   urgency:         'active' (default) or 'passive'
    #   idempotency_key: same key and body replays the original resource; a
    #                    different body for the same key is 409 `idempotency_conflict`.
    #                    nil or "" sends no key.
    def request_ack(prompt:, target: nil, expires_in: UNSET, urgency: UNSET, correlation_id: UNSET, reply_to: UNSET,
                    data: UNSET, idempotency_key: UNSET)
      Guards.require_non_empty(prompt, 'prompt')
      data = Guards.normalize_json(data)
      Guards.assert_structured_data(data)
      PingActions.refuse_data(data, 'A handoff')
      create('ack', prompt, target, expires_in, urgency, UNSET, correlation_id, reply_to, data, idempotency_key)
    end

    # Ask a human a multi-option question (a `question` handoff). Resolves on
    # the first tapped answer. A bare String option is shorthand for
    # `{ 'value' => s, 'label' => s }`; options are 2 to 4.
    def ask(prompt:, options:, target: nil, expires_in: UNSET, urgency: UNSET, correlation_id: UNSET,
            reply_to: UNSET, data: UNSET, idempotency_key: UNSET)
      Guards.require_non_empty(prompt, 'prompt')
      data = Guards.normalize_json(data)
      Guards.assert_structured_data(data)
      PingActions.refuse_data(data, 'A handoff')
      unless options.is_a?(Array) && options.length.between?(2, 4)
        raise Error.new('`options` must contain between 2 and 4 entries for a question handoff.',
                        code: 'invalid_request')
      end

      create('question', prompt, target, expires_in, urgency, normalize_options(options), correlation_id, reply_to,
             data, idempotency_key)
    end

    # A handoff's current state.
    def get(id)
      Guards.require_non_empty(id, 'id')
      @http.request('GET', "/api/agent/handoffs/#{Guards.enc(id)}")
    end

    # Block until the handoff resolves (or expires or is cancelled), looping the
    # bounded long poll under the hood. `expired`, `cancelled` and a negative
    # answer all surface as normal terminal results: nothing is raised for them.
    #
    # Polls start at least 2.1 s apart, so a short `timeout` stays under the
    # route's 30-per-minute limit. A response that is not this handoff in a
    # known state raises Error `invalid_response`. Network failures, 429 and
    # 5xx are retried with backoff (honouring `retry_after`) and reported to
    # `on_retry`, until `cancellation` is cancelled or the outage outlasts the
    # handoff's `expires_at` by 5 minutes (15 minutes of failures while no
    # `expires_at` has been read); that raises Error `unavailable`.
    #
    # `timeout` is each poll's hold in seconds (the server caps it at 25, default 20).
    def wait_for_result(id, timeout: nil, cancellation: nil, on_retry: nil)
      Guards.require_non_empty(id, 'id')
      assert_on_retry(on_retry)
      assert_hold(timeout)
      Polling.poll_until_settled(
        clock: @http.clock,
        poll: -> { wait(id, timeout) },
        validate: ->(value) { validate_wait(value, id) },
        settled: ->(handoff) { TERMINAL_STATES.include?(handoff['state']) },
        expires_at: ->(handoff) { handoff['expires_at'] },
        what: "handoff #{id}",
        min_interval_ms: Polling::MIN_HANDOFF_POLL_INTERVAL_MS,
        cancellation: cancellation, on_retry: on_retry
      )
    end

    # The agent's open handoffs (`state: 'open'`) or bounded recent history
    # (`state: 'all'`, up to 200 per kind), as an Array.
    def list(state: nil)
      result = @http.request('GET', '/api/agent/handoffs', query: { 'state' => state })
      raise Error.new('PingRoom returned an invalid handoffs list.', code: 'invalid_response') unless result.is_a?(Hash)

      result['handoffs'] || []
    end

    private

    # One bounded long poll; returns the (possibly still open) handoff.
    def wait(id, timeout)
      @http.request('GET', "/api/agent/handoffs/#{Guards.enc(id)}/wait",
                    query: { 'timeout' => timeout }, timeout: Polling.wait_timeout_seconds(timeout))
    end

    def validate_wait(value, handoff_id)
      state = value.is_a?(Hash) ? value['state'] : nil
      return value if value.is_a?(Hash) && same_id?(value['id'], handoff_id) && state.is_a?(String) && STATES.include?(state)

      invalid_wait_response('handoff', handoff_id, value, 'state')
    end

    # A bare String option is shorthand for { value, label: value }.
    def normalize_options(options)
      options.map { |option| option.is_a?(String) ? { 'value' => option, 'label' => option } : option }
    end

    def create(kind, prompt, target, expires_in, urgency, options, correlation_id, reply_to, data, idempotency_key)
      body = Guards.drop_unset(
        'kind' => kind, 'prompt' => prompt,
        'audience' => { 'type' => 'direct', 'user_id' => target.nil? || UNSET.equal?(target) ? 'me' : target },
        'expires_in' => expires_in, 'urgency' => urgency, 'options' => options,
        'correlation_id' => correlation_id, 'reply_to' => reply_to, 'data' => data
      )
      @http.request('POST', '/api/agent/handoffs', json: body,
                                                   headers: Guards.optional_idempotency_header(idempotency_key))
    end
  end
end
