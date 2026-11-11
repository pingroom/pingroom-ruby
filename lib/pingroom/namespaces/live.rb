# frozen_string_literal: true

require_relative 'base'

module PingRoom
  # `client.live`: live-status streams, a self-updating card on the room
  # members' lock screen. Requires the `pingroom:live:write` scope. Free
  # accounts get a small daily budget of NEW streams; updates and the terminal
  # Ping of an open stream are never charged, so a card can never be
  # quota-blocked into hanging open. Build the bodies with PingRoom::LiveStatus.
  class Live < Namespace
    CLAIM_ACTIONS = %w[claim release done cancel].freeze

    # What each action's 200 receipt may say, as [claim status, stream state]
    # pairs. `release` has two: letting go reopens a request that can still be
    # taken, but a request past its deadline (or four hours old with none) ends
    # as `expired` with stream state `failed`, exactly as time ends an open
    # one. That is still a 200, and a retry replays it.
    CLAIM_OUTCOMES = {
      'claim' => [%w[claimed running]],
      'release' => [%w[open running], %w[expired failed]],
      'done' => [%w[done done]],
      'cancel' => [%w[cancelled failed]]
    }.freeze

    # Send one stream Ping: start, update, or end, chosen by
    # `live_status['state']` and whether the correlation already exists. `ping`
    # is a Hash such as PingRoom::LiveStatus.progress returns (String or Symbol
    # keys); it is sent as given.
    def push(invite_code, ping)
      Guards.require_non_empty(invite_code, 'invite_code')
      raise Error.new('A live-status Ping must be a Hash.', code: 'invalid_request') unless ping.is_a?(Hash)

      ping = Guards.normalize_json(ping)
      Guards.require_non_empty(ping['correlation_id'], 'correlation_id')
      Guards.assert_structured_data(ping['data'])
      PingActions.refuse_data(ping['data'], 'A live-progress stream')
      Guards.assert_tags(ping['tags'])
      @http.request('POST', "/api/agent/rooms/#{Guards.enc(invite_code)}/live", json: ping)
    end

    # Read back a stream this credential started, so a restarted producer can
    # reconcile instead of opening a duplicate.
    #
    # Returns nil ONLY for a 404 `stream_not_found`: no stream with that
    # correlation id in the last 24 hours. Every other failure raises: a 404
    # for an unknown or deleted room code, and a 403 `room_not_granted`, both
    # propagate rather than being reported as "no stream".
    def get(invite_code, correlation_id)
      Guards.require_non_empty(invite_code, 'invite_code')
      Guards.require_non_empty(correlation_id, 'correlation_id')
      @http.request('GET', "/api/agent/rooms/#{Guards.enc(invite_code)}/live/#{Guards.enc(correlation_id)}")
    rescue Error => e
      return nil if e.status == 404 && e.code == 'stream_not_found'

      raise
    end

    # Act on a "Who's on it?" request as the human this credential acts for:
    # `claim` takes an open request (anyone but its asker), `release` lets go of
    # one you hold, `done` finishes it (its claimer, or its asker at any time)
    # and `cancel` withdraws it (its asker, or a room owner or admin).
    #
    # `release` returns the request to `open` only while it can still be taken.
    # Past its deadline (or four hours after it was made, when it has none) it
    # ends the request as `expired` instead: a 200 whose `claim['status']` is
    # `expired` and whose `state` is `failed`. It is not an error.
    #
    # `notification_id` is the request's `notification_id`, from the #push
    # result or Notifications#list. Repeating your own last action resolves
    # with `idempotent: true`. A refusal raises Error (`claim_conflict` 409,
    # `claim_own_request` 422, `claim_private_rooms_only` 422, `claim_not_found`
    # 404, `forbidden` 403); on 409 and 422 `error.body` carries the request as
    # it now stands. A malformed or mismatched success raises `invalid_response`;
    # the SDK never repeats the transition POST automatically.
    def claim(invite_code, notification_id, action)
      Guards.require_non_empty(invite_code, 'invite_code')
      Guards.require_non_empty(notification_id, 'notification_id')
      action = action.to_s if action.is_a?(Symbol)
      unless action.is_a?(String) && CLAIM_ACTIONS.include?(action)
        raise Error.new('`action` must be claim, release, done or cancel.', code: 'invalid_request')
      end

      result = @http.request('POST',
                             "/api/agent/rooms/#{Guards.enc(invite_code)}/live/#{Guards.enc(notification_id)}/claim",
                             json: { 'action' => action })
      validate_claim_result(result, notification_id, action)
    end

    private

    def validate_claim_result(value, notification_id, action)
      expected = CLAIM_OUTCOMES.fetch(action)
      claim = value.is_a?(Hash) ? value['claim'] : nil
      party = claim.is_a?(Hash) && claim.key?('by') ? claim['by'] : :absent
      valid = value.is_a?(Hash) && same_id?(value['notification_id'], notification_id) &&
              non_empty_string?(value['correlation_id']) && [true, false].include?(value['idempotent']) &&
              claim.is_a?(Hash) &&
              expected.any? { |status, state| claim['status'] == status && value['state'] == state } &&
              [true, false].include?(claim['late']) &&
              (party.nil? || (party.is_a?(Hash) && non_empty_string?(party['id']) && party['name'].is_a?(String))) &&
              claim.key?('at') && (claim['at'].nil? || (claim['at'].is_a?(Numeric) && claim['at'].to_f.finite?))
      return value if valid

      body = { 'expected_notification_id' => notification_id, 'action' => action }
      raise Error.new('PingRoom returned an invalid claim transition receipt.', code: 'invalid_response', body: body)
    end
  end
end
