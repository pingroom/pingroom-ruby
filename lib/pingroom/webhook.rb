# frozen_string_literal: true

require 'json'
require 'openssl'
require_relative 'errors'
require_relative 'guards'
require_relative 'metric_rules'
require_relative 'ping_actions'
require_relative 'transport'
require_relative 'unset'
require_relative 'url'
require_relative 'version'

module PingRoom
  # Webhook helpers, usable without a client or a token.
  #
  # * Webhook.verify_signature checks an OUTGOING webhook PingRoom sent you
  #   (and a Ping button's delivery, which is signed the same way). New
  #   deliveries carry both the legacy timestamp-and-body HMAC and a v2 HMAC
  #   that also binds the delivery id. Verify over the EXACT raw request body;
  #   re-serializing parsed JSON will not match.
  # * Webhook.send_incoming fires a room's INCOMING webhook (the URL carries its
  #   own secret, so no agent token is needed): the one-line CI or deploy Ping.
  #   Pass a top-level `live_status` to drive a Live Activity instead, or a
  #   top-level `metric` to update a room metric (no Ping is sent).
  module Webhook
    SIGNATURE_HEADER = 'X-PingRoom-Signature'
    SIGNATURE_V2_HEADER = 'X-PingRoom-Signature-V2'
    TIMESTAMP_HEADER = 'X-PingRoom-Timestamp'
    DELIVERY_HEADER = 'X-PingRoom-Delivery'
    EVENT_HEADER = 'X-PingRoom-Event'

    # Every field the incoming-webhook endpoint accepts, in the server's own
    # order (WebhookController::trigger's validate block, plus `live_status`,
    # which it detects before that block and routes to the stream handler).
    # `replace_key` is also a server field; it is accepted too and sent last.
    INCOMING_WEBHOOK_FIELDS = %w[
      title message action emoji icon color sound data correlation_id reply_to tags is_urgent requires_ack ack_mode
      ack_timeout_seconds live_status metric
    ].freeze

    DEFAULT_MAX_AGE_SECONDS = 300
    DEFAULT_TIMEOUT = 30

    module_function

    # Constant-time verification of an outgoing-webhook signature. Returns true
    # or false and never raises on a mismatch.
    #
    #   payload:        the raw request body, a String of the exact bytes
    #                   received, NOT a re-serialized object
    #   secret:         the webhook's `signing_secret` (for a Ping button, the
    #                   Ping's `action_signing_secret`)
    #   timestamp:      the X-PingRoom-Timestamp header (Unix seconds)
    #   signature_v2:   the X-PingRoom-Signature-V2 header. When present it MUST
    #                   verify; v1 is not tried
    #   signature:      the legacy X-PingRoom-Signature header (with or without
    #                   the `sha256=` prefix), tried only when `signature_v2` is
    #                   absent and `require_v2` is not set
    #   delivery_id:    the X-PingRoom-Delivery header, bound by v2
    #   require_v2:     refuse a delivery with no v2 signature instead of falling
    #                   back to v1. v1 does not sign X-PingRoom-Delivery, so a
    #                   captured body replayed without its v2 header under a new
    #                   delivery id still passes v1. Every current delivery
    #                   carries v2: set this to true, and always when you
    #                   dedupe on the delivery id
    #   max_age_seconds: allowed timestamp skew (default 300)
    #   now:            the current time (a Time or epoch seconds); for tests
    #
    # Raises TypeError when `payload` is not a String: a body parser that did
    # not capture the raw bytes is a bug in the receiver, and must not look the
    # same as a forged signature.
    def verify_signature(payload:, secret:, timestamp:, signature: nil, signature_v2: nil, delivery_id: nil,
                         require_v2: false, max_age_seconds: DEFAULT_MAX_AGE_SECONDS, now: nil)
      assert_raw_payload!(payload)
      has_v2 = !signature_v2.nil?
      return false if require_v2 == true && !has_v2

      selected = has_v2 ? signature_v2 : signature
      return false unless selected.is_a?(String) && !selected.empty?
      return false unless secret.is_a?(String) && !secret.empty?

      stamp = normalize_timestamp(timestamp)
      return false if stamp.nil?
      return false unless max_age_seconds.is_a?(Numeric) && max_age_seconds.to_f.finite? && max_age_seconds >= 0
      return false if (now_seconds(now) - stamp).abs > max_age_seconds

      provided = normalize_signature(selected)
      return false unless provided && /\A[0-9a-f]{64}\z/.match?(provided)

      prefix = if has_v2
                 id = normalize_delivery_id(delivery_id)
                 return false if id.nil?

                 "v2\n#{stamp_text(timestamp)}\n#{id}\n"
               else
                 "#{stamp_text(timestamp)}."
               end
      expected = OpenSSL::HMAC.hexdigest('SHA256', secret.b, prefix.b + payload.b)
      secure_compare(provided, expected)
    end

    # POST to a room's incoming-webhook URL (which embeds the secret in its
    # path) and return the parsed result Hash. `payload` is a Hash of the wire
    # fields (String or Symbol keys): see INCOMING_WEBHOOK_FIELDS, plus
    # `replace_key`. A field that is not in that list raises instead of being
    # dropped, so a typo is never a silent no-op. `nil` is sent as JSON null; a
    # field left out is not sent.
    #
    #   PingRoom::Webhook.send_incoming(url, { message: 'Build #42 passed', data: { commit: 'abc123' } },
    #                                   idempotency_key: 'build-42')
    #
    # Options: `idempotency_key` (sent as the Idempotency-Key header; nil or ""
    # sends none), `timeout` (seconds, default 30), `transport` (see
    # PingRoom::Transport), `allow_insecure` (plain-http URLs to non-loopback
    # hosts; off by default).
    #
    # Raises Error: `insecure_url`, `invalid_url` (the URL is never echoed: it
    # holds the secret), `redirect_refused`, the server's own code with its
    # status, and `invalid_response` for a 2xx that is not a JSON object with
    # `success: true`.
    def send_incoming(webhook_url, payload = {}, idempotency_key: nil, timeout: DEFAULT_TIMEOUT, transport: nil,
                      allow_insecure: false)
      parsed = Url.assert_secure(webhook_url, allow_insecure)
      if parsed.userinfo
        raise Error.new('Invalid URL (value withheld because it may contain a secret).', code: 'invalid_url')
      end

      body = build_incoming_body(payload)
      headers = { 'Content-Type' => 'application/json', 'Accept' => 'application/json',
                  'User-Agent' => "pingroom-ruby/#{VERSION}" }
      headers.merge!(Guards.optional_idempotency_header(idempotency_key) || {})
      unless timeout.is_a?(Numeric) && timeout.positive?
        raise ArgumentError, "timeout must be a positive number of seconds, got #{timeout.inspect}"
      end

      request = Transport::Request.new(
        'POST', parsed.to_s, headers,
        Guards.generate_json(body, Guards::ENCODE_ERROR, 'invalid_request'),
        timeout
      )
      response = deliver(transport || Transport::NetHttp.new, request, parsed, webhook_url)
      incoming_result(response)
    end

    # ---- internals ---------------------------------------------------------

    def deliver(transport, request, parsed, webhook_url)
      response = transport.call(request)
      unless response.respond_to?(:status) && response.status.is_a?(Integer) && response.respond_to?(:headers)
        raise Error.new('The transport returned something that is not a PingRoom::Transport::Response.',
                        code: 'invalid_response')
      end

      Transport.refuse_redirect!(response)
      response
    rescue Error
      raise
    rescue StandardError => e
      reason = Url.redact_in_message(e.message.to_s, parsed, webhook_url)
      raise NetworkError, "Webhook request failed: #{reason}"
    end

    def incoming_result(response)
      text = response.body.to_s.dup.force_encoding(Encoding::UTF_8).scrub
      json = nil
      unless text.empty?
        begin
          json = JSON.parse(text)
        rescue JSON::ParserError
          json = text
        end
      end
      if !response.ok? || (json.is_a?(Hash) && json['success'] == false)
        raise Error.from_response(response.status, json, response.headers)
      end
      # Every success the endpoint sends is a JSON object with `success: true`.
      # Anything else is a misrouted URL or a proxy's page, not a delivered Ping.
      unless json.is_a?(Hash) && json['success'] == true
        raise Error.invalid_response(response.status, 'a JSON object with `success: true`', json)
      end

      json
    end

    def build_incoming_body(payload)
      raise Error.new('The webhook payload must be a Hash.', code: 'invalid_request') unless payload.is_a?(Hash)

      payload = Guards.normalize_json(payload)
      unknown = payload.keys - INCOMING_WEBHOOK_FIELDS - ['replace_key']
      unless unknown.empty?
        raise Error.new("Unknown webhook field(s): #{unknown.join(', ')}. " \
                        "Accepted: #{(INCOMING_WEBHOOK_FIELDS + ['replace_key']).join(', ')}.", code: 'invalid_request')
      end

      # A webhook URL does not reveal room visibility, so validate the public
      # ceiling here and let the server enforce 120 for private rooms.
      Guards.assert_max_length(payload['message'], Guards::MAX_PUBLIC_PING_MESSAGE_LENGTH, 'message')
      Guards.assert_max_length(payload['title'], Guards::MAX_PING_TITLE_LENGTH, 'title')
      action = Guards.normalize_action_number(payload.key?('action') ? payload['action'] : UNSET)
      Guards.assert_structured_data(payload['data'])
      # Buttons ride an ordinary webhook Ping; a `live_status` body is a stream,
      # whose Ping never carries them (the server answers 422).
      if payload.key?('live_status')
        PingActions.refuse_data(payload['data'], 'A live-progress stream')
      else
        PingActions.assert_data(payload['data'])
      end
      Guards.assert_tags(payload['tags'])
      Guards.assert_replace_key(payload.key?('replace_key') ? payload['replace_key'] : UNSET)
      assert_metric!(payload)

      body = {}
      INCOMING_WEBHOOK_FIELDS.each { |field| body[field] = payload[field] if payload.key?(field) }
      body['action'] = action if body.key?('action') && !action.nil?
      body['replace_key'] = payload['replace_key'] if payload.key?('replace_key')
      body
    end

    # A `metric` body is validated the way Metrics#set validates its arguments,
    # and cannot ride with `live_status`: the server answers 422 rather than
    # pick one.
    def assert_metric!(payload)
      return unless payload.key?('metric')

      if payload.key?('live_status')
        raise Error.new('`metric` cannot be combined with `live_status`; send them as separate requests.',
                        code: 'invalid_request')
      end
      metric = payload['metric']
      unless metric.is_a?(Hash)
        raise Error.new('`metric` must be an object with a `key` and a `value`.', code: 'invalid_request')
      end

      MetricRules.normalize_key(metric['key'], 'metric.key')
      MetricRules.assert_fields(metric, require_value: true, prefix: 'metric.')
    end

    def assert_raw_payload!(payload)
      return if payload.is_a?(String)

      received = payload.nil? ? 'nil' : payload.class.name
      raise TypeError,
            "PingRoom::Webhook.verify_signature: `payload` must be the raw request body as a String, got #{received}. " \
            'Read the raw bytes before any JSON parsing (for Rack: request.body.read).'
    end

    # A String that is safe to match against Unicode patterns, or nil.
    def text_of(value)
      Guards.as_utf8(value, 'value')
    rescue Error
      nil
    end

    def stamp_text(timestamp)
      timestamp.is_a?(String) ? Guards.js_trim(text_of(timestamp) || '') : timestamp.to_s
    end

    # The Unix-seconds Integer of a timestamp header, or nil.
    def normalize_timestamp(timestamp)
      return nil if timestamp.nil?

      text = stamp_text(timestamp)
      return nil unless /\A[0-9]+\z/.match?(text)

      seconds = text.to_i
      seconds <= 9_007_199_254_740_991 ? seconds : nil
    end

    def now_seconds(now)
      case now
      when nil then Time.now.to_f
      when Time then now.to_f
      when Numeric then now
      else raise ArgumentError, '`now` must be a Time or epoch seconds'
      end
    end

    def normalize_signature(signature)
      text = text_of(signature)
      return nil if text.nil?

      text = Guards.js_trim(text)
      (text.start_with?('sha256=') ? text.delete_prefix('sha256=') : text).downcase
    end

    def normalize_delivery_id(delivery_id)
      text = delivery_id.is_a?(String) ? text_of(delivery_id) : nil
      text && /\A[\x21-\x7e]{1,255}\z/.match?(text) ? text : nil
    end

    # Constant-time compare of two equal-length lowercase-hex strings.
    def secure_compare(left, right)
      return false unless left.bytesize == right.bytesize

      OpenSSL.fixed_length_secure_compare(left, right)
    end

    private_class_method :deliver, :incoming_result, :build_incoming_body, :assert_metric!, :assert_raw_payload!,
                         :text_of, :stamp_text, :normalize_timestamp, :now_seconds, :normalize_signature,
                         :normalize_delivery_id, :secure_compare
  end
end
