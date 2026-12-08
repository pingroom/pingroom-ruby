# frozen_string_literal: true

require_relative 'errors'
require_relative 'guards'
require_relative 'unset'

module PingRoom
  # Room metric limits and the checks that mirror the server's RoomMetricRules
  # (laravel/app/Support/RoomMetricRules.php), so a typo fails here, before a
  # request, instead of as a 422. The server stays authoritative: it also knows
  # the stored metric (a partial update is judged by the stored format) and the
  # ISO 4217 code list, so nothing here is stricter than it. Only the [A-Z]{3}
  # shape of a currency code is checked.
  module MetricRules
    # Metrics one room can hold (RoomMetric::MAX_PER_ROOM).
    MAX_METRICS_PER_ROOM = 8
    # Every format, in the server's order (RoomMetric::FORMATS).
    METRIC_FORMATS = %w[number currency percent unit text].freeze
    MAX_METRIC_KEY_LENGTH = 40
    # A key as the server stores it.
    METRIC_KEY_PATTERN = /\A[a-z0-9][a-z0-9_-]{0,39}\z/
    MAX_METRIC_LABEL_LENGTH = 24
    MAX_METRIC_UNIT_LENGTH = 8
    MAX_METRIC_TEXT_VALUE_LENGTH = 24
    # Largest magnitude a numeric value may have.
    MAX_METRIC_ABSOLUTE_VALUE = 10**15

    CURRENCY_SHAPE = /\A[A-Z]{3}\z/
    # A plain decimal, the only text the server reads as a number: no exponent,
    # hex, padding, NaN or Infinity.
    DECIMAL = /\A-?[0-9]+(?:\.[0-9]+)?\z/
    CONTROL = /[\u0000-\u001F\u007F-\u009F]/

    module_function

    def invalid(message)
      Error.new(message, code: 'invalid_request')
    end

    # The key the server addresses a metric by: trimmed and lowercased (ASCII
    # only, like PHP's strtolower), then checked against METRIC_KEY_PATTERN.
    def normalize_key(key, field = 'key')
      raise invalid("`#{field}` must be a string.") unless key.is_a?(String)

      normalized = Guards.js_trim(Guards.as_utf8(key, field)).downcase(:ascii)
      return normalized if METRIC_KEY_PATTERN.match?(normalized)

      raise invalid("`#{field}` must be 1–#{MAX_METRIC_KEY_LENGTH} characters: letters, digits, \"-\" and \"_\", " \
                    'starting with a letter or digit.')
    end

    def assert_short_text(value, max, field)
      raise invalid("`#{field}` must be a string.") unless value.is_a?(String)

      text = Guards.js_trim(Guards.as_utf8(value, field))
      raise invalid("`#{field}` must be 1–#{max} characters.") if text.empty? || text.length > max
      raise invalid("`#{field}` must not contain control characters.") if CONTROL.match?(text)

      text
    end

    # A numeric value must be a finite number (or a plain decimal String)
    # within +/-1e15.
    def assert_numeric_value(value, format, field)
      label = format.nil? ? 'a number' : "a number for the #{format} format"
      number = case value
               when Integer, Float then value
               when String
                 text = Guards.js_trim(Guards.as_utf8(value, field))
                 text.match?(DECIMAL) ? Rational(text) : nil
               end
      if number.nil? || value == true || value == false
        raise invalid("`#{field}` must be #{label}: a finite number, or a plain decimal string such as \"12.5\".")
      end
      raise invalid("`#{field}` must be a finite number (not NaN or Infinity).") if number.is_a?(Float) && !number.finite?
      return if number.abs <= MAX_METRIC_ABSOLUTE_VALUE

      raise invalid("`#{field}` must have an absolute value of at most #{MAX_METRIC_ABSOLUTE_VALUE}.")
    end

    def assert_text_value(value, field)
      raise invalid("`#{field}` must be a string for the text format.") unless value.is_a?(String)

      text = Guards.as_utf8(value, field)
      if Guards.laravel_trim(text).length > MAX_METRIC_TEXT_VALUE_LENGTH || Guards.js_trim(text).empty?
        raise invalid("`#{field}` must be 1–#{MAX_METRIC_TEXT_VALUE_LENGTH} characters for the text format.")
      end
      raise invalid("`#{field}` must not contain control characters.") if CONTROL.match?(text)
    end

    # Check the fields of one metric write (a Hash with String keys; a key that
    # is absent was not given): the value (required when `require_value`), and
    # the optional label, format and unit. Used by Metrics#set and by the
    # `metric` of an incoming webhook, which share the server rule.
    #
    # A value with no `format` is a number or a String: the server makes a new
    # metric `number` or `text` by its type and judges an existing one by its
    # stored format, so only what holds for either is checked.
    def assert_fields(fields, require_value:, prefix: '')
      name = ->(field) { "#{prefix}#{field}" }
      value = fields['value']
      format = fields.key?('format') ? fields['format'] : UNSET
      label = fields.key?('label') ? fields['label'] : UNSET
      unit = fields['unit']

      if !UNSET.equal?(format) && !METRIC_FORMATS.include?(format)
        raise invalid("`#{name.call('format')}` must be one of: #{METRIC_FORMATS.join(', ')}.")
      end

      assert_short_text(label, MAX_METRIC_LABEL_LENGTH, name.call('label')) unless UNSET.equal?(label)

      unless unit.nil?
        if !UNSET.equal?(format) && !%w[currency unit].include?(format)
          raise invalid("`#{name.call('unit')}` is only allowed with the currency and unit formats.")
        end

        text = assert_short_text(unit, MAX_METRIC_UNIT_LENGTH, name.call('unit'))
        if format == 'currency' && !CURRENCY_SHAPE.match?(text.upcase)
          raise invalid("`#{name.call('unit')}` for the currency format must be an ISO 4217 code such as USD.")
        end
      end

      if value.nil?
        raise invalid("`#{name.call('value')}` is required.") if require_value

        return
      end
      unless value.is_a?(Numeric) || value.is_a?(String)
        raise invalid("`#{name.call('value')}` must be a number or a string.")
      end

      if format == 'text'
        assert_text_value(value, name.call('value'))
      elsif !UNSET.equal?(format) || value.is_a?(Numeric)
        assert_numeric_value(value, UNSET.equal?(format) ? nil : format, name.call('value'))
      else
        text = Guards.as_utf8(value, name.call('value'))
        if Guards.laravel_trim(text).length > MAX_METRIC_TEXT_VALUE_LENGTH || Guards.js_trim(text).empty? ||
           CONTROL.match?(text)
          raise invalid("`#{name.call('value')}` must be a number, or a string of 1–#{MAX_METRIC_TEXT_VALUE_LENGTH} " \
                        'characters without control characters.')
        end
      end
    end
  end
end
