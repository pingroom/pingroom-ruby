# frozen_string_literal: true

require_relative '../errors'
require_relative '../guards'
require_relative '../ping_actions'
require_relative '../polling'
require_relative '../unset'

module PingRoom
  # What every namespace (client.notifications, client.questions, ...) shares.
  class Namespace
    def initialize(http)
      @http = http
    end

    # Never prints the HTTP client, which holds the token.
    def inspect
      "#<#{self.class.name}>"
    end
    alias_method :to_s, :inspect

    private

    # UUIDs are case-insensitive; a caller may hold an id in either case.
    def same_id?(received, expected)
      received.is_a?(String) && received.downcase == expected.downcase
    end

    def non_empty_string?(value)
      value.is_a?(String) && !Guards.js_trim(value).empty?
    end

    def invalid_wait_response(subject, expected_id, value, state_field)
      received = value.is_a?(Hash) ? value : {}
      body = {
        'expected_id' => expected_id,
        'received_id' => string_or_nil(received['id']),
        state_field => string_or_nil(received[state_field])
      }
      raise Error.new("PingRoom returned an invalid #{subject} wait response.", code: 'invalid_response', body: body)
    end

    def string_or_nil(value)
      value.is_a?(String) ? value : nil
    end

    # `on_retry`, when given, must be callable: a NoMethodError mid-outage
    # would hide the real failure.
    def assert_on_retry(on_retry)
      return if on_retry.nil? || on_retry.respond_to?(:call)

      raise Error.new('`on_retry` must be callable (a Proc or a lambda).', code: 'invalid_request')
    end

    # The `timeout:` of a long poll, in seconds: nil leaves the server default.
    def assert_hold(timeout)
      return if timeout.nil? || (timeout.is_a?(Numeric) && !timeout.is_a?(Complex) && timeout.to_f.finite?)

      raise Error.new('`timeout` must be a number of seconds.', code: 'invalid_request')
    end
  end
end
