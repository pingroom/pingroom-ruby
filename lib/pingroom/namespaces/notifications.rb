# frozen_string_literal: true

require_relative 'base'

module PingRoom
  # `client.notifications`: history, one-shot waits, replace, withdraw and the
  # listen loop.
  class Notifications < Namespace
    # One page of history (polling fallback; prefer #wait or #listen for real
    # time). Returns the server's page Hash (`data`, `current_page`, ...) with
    # each row's `room` carrying `code` as well as `invite_code`, as #listen
    # rows do. A `nil` filter is left out of the request.
    #
    #   type:  'received' or 'sent'
    #   room_id: only Pings in this room (the room's id, not its invite code)
    #   tag:   only Pings carrying this tag
    #   date:  the server's date filter
    #   limit: page size, 1-25 (omit for the server's legacy default of 50)
    #   page:  page number, from 1
    #   notifications_per_page: deprecated; sent as `limit` when `limit` is nil
    def list(type: nil, room_id: nil, tag: nil, date: nil, limit: nil, page: nil, notifications_per_page: nil)
      Guards.assert_tag(tag)
      result = @http.request('GET', '/api/agent/notifications', query: {
                               'type' => type, 'room_id' => room_id, 'tag' => tag, 'date' => date,
                               'limit' => limit.nil? ? notifications_per_page : limit, 'page' => page
                             })
      unless result.is_a?(Hash) && result['data'].is_a?(Array)
        raise Error.new('PingRoom returned an invalid notifications page.', code: 'invalid_response')
      end

      result.merge('data' => result['data'].map { |row| with_room_code(row) })
    end

    # One visible notification, including its current acknowledgement state.
    def get(notification_id)
      Guards.require_non_empty(notification_id, 'notification_id')
      @http.request('GET', "/api/agent/notifications/#{Guards.enc(notification_id)}")
    end

    # Replace the title, message and data of a Ping this credential already
    # sent. The notification on each recipient's phone changes in place:
    # silently (no second notification, no sound), with unread counts
    # unchanged. Returns the Ping, with `edited_at` set.
    #
    #   ping = client.broadcast('ab12cd', message: 'Build 41: running')
    #   client.notifications.replace('ab12cd', ping['id'], message: 'Build 41: green')
    #
    # `title:` and `data:` keep their current value when left out; `nil` clears
    # them. The same text and data again is a no-op: it answers 200 and pushes
    # nothing. A replacement counts like a send against the free plan's daily
    # agent Ping limit and takes no idempotency key.
    #
    # Only an ordinary Ping you sent in a private room, under 24 hours old and
    # replaced fewer than 20 times, can be replaced. Every refusal has its own
    # Error#code (PingRoom::REPLACE_ERROR_CODES); a 404 with no code means the
    # server has replacing switched off.
    def replace(invite_code, notification_id, message:, title: UNSET, data: UNSET)
      Guards.require_non_empty(invite_code, 'invite_code')
      Guards.require_non_empty(notification_id, 'notification_id')
      data = Guards.normalize_json(data)
      Guards.require_non_empty(message, 'message')
      Guards.assert_max_length(message, Guards::MAX_PUBLIC_PING_MESSAGE_LENGTH, 'message')
      Guards.assert_max_length(title, Guards::MAX_PING_TITLE_LENGTH, 'title')
      Guards.assert_structured_data(data)
      # A replacement never adds, changes or removes buttons (the server answers
      # 422 on `data.actions`), and a Ping that has buttons cannot be replaced.
      PingActions.refuse_data(data, 'A replacement')
      @http.request('PUT', "/api/agent/rooms/#{Guards.enc(invite_code)}/notifications/#{Guards.enc(notification_id)}",
                    json: Guards.drop_unset('message' => message, 'title' => title, 'data' => data))
    end

    # Take back a Ping this credential already sent. The notification is
    # removed from each recipient's Lock Screen and Notification Center, and the
    # Ping stays in the room's history with its text and `withdrawn_at` set.
    # Unread counts do not change. Returns the Ping.
    #
    # Taking back a Ping that is already withdrawn is a harmless no-op. It does
    # not count against the free plan's daily agent Ping limit, and a withdrawn
    # Ping can no longer be replaced. Only an ordinary Ping you sent in a
    # private room and under 24 hours old can be withdrawn. Every refusal has
    # its own Error#code (PingRoom::WITHDRAW_ERROR_CODES); a 404 with no code
    # means the server has withdrawing switched off. Removal is best effort.
    def withdraw(invite_code, notification_id)
      Guards.require_non_empty(invite_code, 'invite_code')
      Guards.require_non_empty(notification_id, 'notification_id')
      @http.request('POST',
                    "/api/agent/rooms/#{Guards.enc(invite_code)}/notifications/#{Guards.enc(notification_id)}/withdraw",
                    json: {})
    end

    # One bounded long poll for an ack-required Ping. The returned state may
    # still be `open` when the hold elapses; call again to keep waiting. Returns
    # `{ 'id' => ..., 'action_state' => { 'status' => 'open' | 'acked' | 'expired', ... } }`.
    #
    # `timeout` is the hold in seconds (0-30, default 20).
    def wait_for_acknowledgement(notification_id, timeout: nil)
      Guards.require_non_empty(notification_id, 'notification_id')
      assert_hold(timeout)
      @http.request('GET', "/api/agent/notifications/#{Guards.enc(notification_id)}/ack/wait",
                    query: { 'timeout' => timeout }, timeout: Polling.wait_timeout_seconds(timeout))
    end

    # One long poll: answers as soon as new Pings land, or with an empty list
    # at the timeout. Without `after` it answers at once with no Pings and the
    # current head cursor, so pass the cursor from a previous call.
    #
    #   after:   a cursor (a notification id)
    #   timeout: seconds to hold the connection (0-30, default 20)
    #   limit:   Pings to return (1-100, default 50)
    #   tag:     only wait for Pings carrying this tag
    def wait(after: nil, timeout: nil, limit: nil, tag: nil)
      Guards.assert_tag(tag)
      assert_hold(timeout)
      @http.request('GET', '/api/agent/notifications/wait',
                    query: { 'after' => after, 'timeout' => timeout, 'limit' => limit, 'tag' => tag },
                    timeout: Polling.wait_timeout_seconds(timeout))
    end

    # Continuous real-time inbound: long polls in a loop, advancing the cursor
    # and yielding each new Ping (a Hash). Stops when `cancellation` is
    # cancelled, or when the block breaks. Without a block it returns an
    # Enumerator.
    #
    #   client.notifications.listen(cancellation: cancel) { |ping| puts ping['message'] }
    #
    # It reads the current head first, so only Pings that land after the call
    # are delivered. Transient failures (network errors, request timeouts, 429
    # and 5xx) are retried with a backoff based on `backoff_ms` (default 1000,
    # at least 250), doubling up to 30 s and waiting out a server
    # `retry_after`; `on_error` is called with each one. Any other failure (a
    # 401 after the credential is revoked, a 403) ends the loop by raising.
    # Polls after an empty answer start at least 2.1 s apart.
    #
    # `listen` delivers what the other members of your rooms send. It leaves out
    # everything sent as the connected account.
    def listen(after: nil, timeout: nil, limit: nil, tag: nil, cancellation: nil, on_error: nil, backoff_ms: nil,
               &block)
      unless block
        return enum_for(:listen, after: after, timeout: timeout, limit: limit, tag: tag, cancellation: cancellation,
                                 on_error: on_error, backoff_ms: backoff_ms)
      end

      Guards.assert_tag(tag)
      assert_hold(timeout)
      run_listen(after, timeout, limit, tag, cancellation, on_error, backoff_ms || Polling::TRANSIENT_BACKOFF_BASE_MS,
                 &block)
      nil
    end

    private

    def run_listen(after, timeout, limit, tag, cancellation, on_error, backoff_ms, &)
      clock = @http.clock
      cursor = after
      head_read = !cursor.nil?
      failures = 0
      until cancellation&.cancelled?
        # The head read is an immediate answer by design; only polls ahead of
        # the cursor are spaced.
        polled_forward = head_read
        poll_started_at = clock.now_ms
        begin
          # The head read exists to obtain a cursor, so it must carry one.
          answer = head_read ? wait(after: cursor, timeout: timeout, limit: limit, tag: tag) : wait(timeout: 0)
          result = validate_listen_result(answer, !head_read)
        rescue StandardError => e
          return if cancellation&.cancelled?
          # A revoked credential or a bad request never heals; only network
          # failures, deadlines, 429 and 5xx are retried.
          raise unless Polling.transient?(e)

          failures += 1
          on_error&.call(e)
          clock.sleep([Polling.transient_delay_ms(e, failures, backoff_ms),
                       Polling::MIN_LISTEN_POLL_INTERVAL_MS - (clock.now_ms - poll_started_at)].max / 1000.0,
                      cancellation)
          next
        end
        failures = 0
        head_read = true
        cursor = result['cursor'] || cursor
        result['notifications'].each(&)
        # Sleep between polls so cancellation can run. After an empty answer also
        # keep polls a floor apart, so `timeout: 0` or an early-answering proxy
        # cannot spin the loop.
        spacing_ms = if polled_forward && result['notifications'].empty?
                       [0, Polling::MIN_LISTEN_POLL_INTERVAL_MS - (clock.now_ms - poll_started_at)].max
                     else
                       0
                     end
        clock.sleep(spacing_ms / 1000.0, cancellation)
      end
    end

    # A 2xx that is not a wait answer (a captive portal's HTML, a proxy's error
    # page served as 200) must not end `listen` with a bare NoMethodError, nor
    # advance its cursor.
    def validate_listen_result(value, require_cursor)
      valid = value.is_a?(Hash) && value['notifications'].is_a?(Array) &&
              value['notifications'].all?(Hash) &&
              (value.key?('cursor') ? value['cursor'].is_a?(String) : !require_cursor)
      return value if valid

      raise Error.new('PingRoom returned an invalid notifications wait response.', code: 'invalid_response')
    end

    def with_room_code(row)
      return row unless row.is_a?(Hash)

      room = row['room']
      without_room = row.except('room')
      # A row with no room loses the key, as in the TypeScript SDK.
      return without_room unless room.is_a?(Hash)

      without_room.merge('room' => room.merge('code' => room['invite_code']))
    end
  end
end
