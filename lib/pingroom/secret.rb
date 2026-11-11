# frozen_string_literal: true

module PingRoom
  # Holds the bearer token. Every textual rendering (to_s, inspect, pp, JSON)
  # says "[redacted]", so a logger or a debugger that prints an object holding
  # one never prints the token. The only way to read it is #reveal.
  class Secret
    REDACTED = '[redacted]'

    def initialize(value)
      @value = value.nil? ? nil : value.to_s.dup.freeze
    end

    def reveal
      @value
    end

    def empty?
      @value.nil? || @value.empty?
    end

    def to_s = empty? ? '' : REDACTED
    def inspect = empty? ? 'nil' : REDACTED
    def to_json(*) = empty? ? 'null' : REDACTED.to_json
    def as_json(*) = empty? ? nil : REDACTED

    def pretty_print(queue)
      queue.text(inspect)
    end

    def pretty_print_cycle(queue)
      queue.text(inspect)
    end
  end
end
