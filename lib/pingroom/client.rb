# frozen_string_literal: true

require_relative 'errors'
require_relative 'guards'
require_relative 'http_client'
require_relative 'ping_actions'
require_relative 'unset'
require_relative 'namespaces/notifications'
require_relative 'namespaces/live'
require_relative 'namespaces/questions'
require_relative 'namespaces/approvals'
require_relative 'namespaces/handoffs'
require_relative 'namespaces/metrics'
require_relative 'namespaces/attachments'

module PingRoom
  DEFAULT_BASE_URL = 'https://api.pingroom.io'

  # The PingRoom agent API client.
  #
  #   client = PingRoom::Client.new(token: ENV.fetch('PINGROOM_TOKEN'))
  #   client.broadcast('ab12cd', message: 'Deploy shipped')
  #
  # Options:
  #
  #   token:          the agent credential (a Bearer token)
  #   base_url:       the API origin. Defaults to the PINGROOM_API_URL or
  #                   PINGROOM_BASE_URL environment variable, else
  #                   https://api.pingroom.io. It must be https, except to a
  #                   loopback host or with `allow_insecure: true`
  #   timeout:        the per-request deadline in seconds (default 30). A long
  #                   poll (wait, listen, wait_for_*) uses its own hold time plus
  #                   10 s instead
  #   transport:      an object answering `call(request)`; see PingRoom::Transport
  #   user_agent:     overrides `pingroom-ruby/<version>`
  #   allow_insecure: allow plain-http base URLs to non-loopback hosts
  #   clock:          an object answering `now_ms` and `sleep(seconds, cancellation)`,
  #                   which the wait loops use; tests replace it
  #
  # The token never appears in #inspect, #to_s, `pp` or an error message.
  class Client
    attr_reader :notifications, :live, :questions, :approvals, :handoffs, :metrics, :attachments

    def initialize(token: nil, base_url: nil, timeout: nil, transport: nil, user_agent: nil, allow_insecure: false,
                   clock: nil)
      @http = HttpClient.new(
        base_url: base_url || env_base_url || DEFAULT_BASE_URL, token: token, timeout: timeout,
        transport: transport, user_agent: user_agent, allow_insecure: allow_insecure, clock: clock
      )
      @notifications = Notifications.new(@http)
      @live = Live.new(@http)
      @questions = Questions.new(@http)
      @approvals = Approvals.new(@http)
      @handoffs = Handoffs.new(@http)
      @metrics = Metrics.new(@http)
      @attachments = Attachments.new(@http)
    end

    # Replace the credential. Pass nil to clear it.
    def token=(token)
      @http.token = token
    end

    # The credential, for the rare caller that must read it back.
    def token
      @http.token
    end

    def base_url
      @http.base_url
    end

    # Broadcast a Ping to every member of a room you own. Returns the Ping Hash
    # as the server sent it.
    #
    # Pass `idempotency_key:` and reuse it when retrying after a timeout or a
    # network error: a send the server already committed is replayed, never
    # delivered twice. It is sent as the Idempotency-Key header, never in the
    # body.
    #
    # Pass `replace_key:` to keep updating one Ping instead of sending a new
    # one each time: while your earlier Ping with that key is replaceable the
    # call replaces it in place and answers with that Ping and `replaced: true`.
    #
    #   message:           the visible body: at most 120 characters in a private
    #                      room, 160 in a public one (the SDK checks 160; the
    #                      server applies the room's limit)
    #   title:             at most 40 characters
    #   action_number:     a Quick Ping slot, 1-16
    #   action_icon:       an icon for the Ping
    #   data:              structured data, a Hash (at most 25 keys, 8 KB as PHP
    #                      measures it). Reserved keys: `url` + `button_label`
    #                      (PingRoom.link_ping), `location` (PingRoom.location_ping),
    #                      `actions` (PingRoom::PingAction)
    #   correlation_id, reply_to: at most 255 characters each
    #   tags:              up to 10 labels (1-32 characters: a-z, 0-9, "-", "_")
    #   replace_key:       1-64 characters: letters, digits, ". _ : -"
    #   attachment_ids:    ids from client.attachments.upload (at most 4)
    #   requires_ack:      open the acknowledgement lifecycle for this Ping
    #   ack_mode:          'any' (default) or 'all'
    #   is_urgent:         deliver time-sensitive; independent of `requires_ack`
    #   ack_timeout_seconds: 60-86400, or nil for no deadline
    #
    # A field left out is not sent; a field set to nil is sent as JSON null.
    def broadcast(invite_code, message:, title: UNSET, action_number: UNSET, action_icon: UNSET, data: UNSET,
                  correlation_id: UNSET, reply_to: UNSET, tags: UNSET, replace_key: UNSET, attachment_ids: UNSET,
                  requires_ack: UNSET, ack_mode: UNSET, is_urgent: UNSET, ack_timeout_seconds: UNSET,
                  idempotency_key: UNSET)
      data = Guards.normalize_json(data)
      action_number = Guards.normalize_action_number(action_number)
      assert_ping(message, title, action_number, data, tags, replace_key)
      headers = Guards.idempotency_header(idempotency_key)
      body = Guards.drop_unset(
        'message' => message, 'title' => title, 'action_number' => action_number, 'action_icon' => action_icon,
        'data' => data, 'correlation_id' => correlation_id, 'reply_to' => reply_to, 'tags' => tags,
        'attachment_ids' => attachment_ids, 'requires_ack' => requires_ack, 'ack_mode' => ack_mode,
        'is_urgent' => is_urgent, 'ack_timeout_seconds' => ack_timeout_seconds, 'replace_key' => replace_key
      )
      @http.request('POST', "/api/agent/rooms/#{Guards.enc(invite_code)}/notifications", json: body, headers: headers)
    end

    # What a logger or a debugger sees: the API origin, never the credential.
    def to_h
      @http.to_h
    end

    def inspect
      "#<#{self.class.name} base_url=#{base_url.inspect} token=#{@http.to_h[:token].nil? ? 'nil' : Secret::REDACTED}>"
    end
    alias_method :to_s, :inspect

    def pretty_print(queue)
      queue.text(inspect)
    end

    private

    def env_base_url
      [ENV.fetch('PINGROOM_API_URL', nil), ENV.fetch('PINGROOM_BASE_URL', nil)].find { |value| value && !value.empty? }
    end

    def assert_ping(message, title, action_number, data, tags, replace_key)
      Guards.require_non_empty(message, 'message')
      # The invite code does not expose room visibility. Permit the public-room
      # ceiling locally; Laravel applies 120 for private and 160 for public rooms.
      Guards.assert_max_length(message, Guards::MAX_PUBLIC_PING_MESSAGE_LENGTH, 'message')
      Guards.assert_max_length(title, Guards::MAX_PING_TITLE_LENGTH, 'title')
      Guards.normalize_action_number(action_number)
      Guards.assert_structured_data(data)
      PingActions.assert_data(data)
      Guards.assert_tags(tags)
      Guards.assert_replace_key(replace_key)
    end
  end

  # PingRoom.new(...) is PingRoom::Client.new(...).
  def self.new(**options)
    Client.new(**options)
  end
end
