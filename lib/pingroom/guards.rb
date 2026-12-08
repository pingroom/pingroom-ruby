# frozen_string_literal: true

require 'json'
require_relative 'errors'
require_relative 'unset'

module PingRoom
  # Client-side checks that mirror the server's rules, so a request the server
  # would refuse fails here, before any bytes are sent. Nothing here is
  # stricter than the server; where this SDK and the server disagree today the
  # difference is pinned in test/contract_structured_ping_vectors_test.rb.
  #
  # A value that is UNSET was not given and a `nil` is a JSON null; see UNSET.
  module Guards
    module_function

    # The structured-`data` limits, in the server's own measure.
    MAX_DATA_BYTES = 8 * 1024
    MAX_DATA_KEYS = 25
    MAX_PRIVATE_PING_MESSAGE_LENGTH = 120
    MAX_PUBLIC_PING_MESSAGE_LENGTH = 160
    MAX_PING_TITLE_LENGTH = 40

    # Mirrors App\Support\PingTagRules: at most 10 tags, each 1-32 characters.
    MAX_PING_TAGS = 10
    MAX_PING_TAG_LENGTH = 32
    PING_TAG_PATTERN = /\A[a-z0-9][a-z0-9_-]{0,31}\z/

    # Mirrors App\Support\PingReplacement.
    MAX_REPLACE_KEY_LENGTH = 64
    REPLACE_KEY_PATTERN = /\A[A-Za-z0-9._:-]+\z/

    MAX_IDEMPOTENCY_KEY_LENGTH = 255

    ENCODE_ERROR = 'The request body could not be encoded as JSON (invalid UTF-8, NaN or Infinity?).'

    # What JavaScript's String#trim removes (WhiteSpace and LineTerminator).
    # Ruby's String#strip removes only ASCII whitespace.
    JS_WHITESPACE = '\t\n\v\f\r    -     　﻿'
    JS_TRIM_LEADING = /\A[#{JS_WHITESPACE}]+/
    JS_TRIM_TRAILING = /[#{JS_WHITESPACE}]+\z/
    TAG_TRIM_LEADING = /\A[#{JS_WHITESPACE}​]+/
    TAG_TRIM_TRAILING = /[#{JS_WHITESPACE}​]+\z/

    # What the server's TrimStrings middleware strips from both ends of every
    # string field before it validates (Illuminate\Support\Str::trim): PCRE's \s
    # (JavaScript's whitespace plus U+0085), NUL, and Str::INVISIBLE_CHARACTERS.
    # The same set as `trimLikeLaravel` in the TypeScript SDK, written as escapes.
    LARAVEL_TRIM_CLASS = '\u0000\u0009-\u000D\u0020\u0085\u00A0\u00AD\u034F\u061C\u115F\u1160\u1680\u17B4\u17B5' \
                         '\u180E\u2000-\u200F\u2028\u2029\u202F\u205F-\u2065\u206A-\u206F\u2800\u3000\u3164' \
                         '\u{FEFF}\u{FFA0}\u{1D159}\u{1D173}-\u{1D17A}\u{E0020}'
    LARAVEL_TRIM_LEADING = /\A[#{LARAVEL_TRIM_CLASS}]+/
    LARAVEL_TRIM_TRAILING = /[#{LARAVEL_TRIM_CLASS}]+\z/

    # PHP trim()'s default set: what the server strips from both ends of an
    # Idempotency-Key.
    SERVER_TRIM_LEADING = /\A[ \t\n\r\x00\x0b]+/
    SERVER_TRIM_TRAILING = /[ \t\n\r\x00\x0b]+\z/

    def invalid(message, code = 'invalid_request')
      Error.new(message, code: code)
    end

    def js_trim(value)
      value.sub(JS_TRIM_LEADING, '').sub(JS_TRIM_TRAILING, '')
    end

    # A string as the server measures it: trimmed the way TrimStrings trims it.
    # A length cap counts this; what is sent stays as given.
    def laravel_trim(value)
      value.sub(LARAVEL_TRIM_LEADING, '').sub(LARAVEL_TRIM_TRAILING, '')
    end

    # `value` as UTF-8 text, or an Error when it is not valid text. A String
    # tagged binary (ASCII-8BIT) is read as UTF-8, which is what the JSON body
    # will say it is.
    def as_utf8(value, field = 'value', code = 'invalid_request')
      text = if value.encoding == Encoding::UTF_8 then value
             elsif [Encoding::BINARY, Encoding::US_ASCII].include?(value.encoding)
               value.dup.force_encoding(Encoding::UTF_8)
             else
               value.encode(Encoding::UTF_8)
             end
      raise invalid("`#{field}` must be valid UTF-8 text.", code) unless text.valid_encoding?

      text
    rescue EncodingError
      raise invalid("`#{field}` must be valid UTF-8 text.", code)
    end

    # Unicode code points, as Laravel's multibyte string rules count them.
    def character_length(value)
      value.length
    end

    def assert_max_length(value, max, field)
      return if value.nil? || UNSET.equal?(value)
      raise invalid("`#{field}` must be a string.") unless value.is_a?(String)

      # Measured after the server's trim: padding it strips never counts.
      length = character_length(laravel_trim(as_utf8(value, field)))
      return if length <= max

      raise invalid("`#{field}` may have at most #{max} characters (got #{length}).")
    end

    def require_non_empty(value, field)
      return if value.is_a?(String) && !js_trim(as_utf8(value, field)).empty?

      raise invalid("`#{field}` is required.")
    end

    # Bytes a JSON string takes as PHP's default json_encode() writes it, which
    # is what the server's 8 KB cap measures: every non-ASCII UTF-16 unit
    # becomes a six-byte \uXXXX escape (an astral character is two units, so
    # twelve bytes) and `/` becomes `\/`.
    def server_json_byte_length(json)
      bytes = 0
      json.each_codepoint do |code|
        bytes += if code > 0xFFFF then 12
                 elsif code > 0x7F then 6
                 elsif code == 0x2F then 2
                 else 1
                 end
      end
      bytes
    end

    # JSON.generate with every failure turned into one Error.
    def generate_json(value, message, code)
      JSON.generate(value)
    rescue JSON::JSONError, EncodingError, TypeError, ArgumentError
      raise invalid(message, code)
    end

    def assert_structured_data(data)
      return if data.nil? || UNSET.equal?(data)
      raise invalid('`data` must be a JSON object (not an array or scalar).', 'invalid_data') unless data.is_a?(Hash)

      if data.size > MAX_DATA_KEYS
        raise invalid("`data` may have at most #{MAX_DATA_KEYS} keys (got #{data.size}).", 'invalid_data')
      end

      encoded = generate_json(data, '`data` must be JSON-serializable.', 'invalid_data')
      bytes = server_json_byte_length(encoded)
      return if bytes <= MAX_DATA_BYTES

      raise invalid("`data` is too large (#{bytes} bytes, max #{MAX_DATA_BYTES}).", 'invalid_data')
    end

    # What the server does to a tag before it checks it: trim, then lowercase
    # ASCII only (PHP 8's strtolower), so a non-ASCII letter never folds into a
    # valid one. The trim set is a superset of the server's.
    def normalize_tag(tag)
      as_utf8(tag, 'tags').sub(TAG_TRIM_LEADING, '').sub(TAG_TRIM_TRAILING, '').downcase(:ascii)
    end

    def tag_shape
      "a tag is 1 to #{MAX_PING_TAG_LENGTH} characters: lowercase letters, digits, \"-\" and \"_\", " \
        'starting with a letter or digit'
    end

    def assert_tag_text(tag, field)
      return if PING_TAG_PATTERN.match?(tag)

      shown = tag.length > 40 ? "#{tag[0, 40]}…" : tag
      raise invalid("`#{field}` #{shown.inspect} is not a valid tag: #{tag_shape}.")
    end

    # Check a Ping's `tags` the way the server does: trimmed, lowercased,
    # blanks dropped and duplicates removed first, then at most 10, each
    # matching the tag rule. The payload is sent as given.
    def assert_tags(tags, field = 'tags')
      return if tags.nil? || UNSET.equal?(tags)
      raise invalid("`#{field}` must be an array of strings.") unless tags.is_a?(Array) && tags.all?(String)

      normalized = tags.map { |tag| normalize_tag(tag) }.reject(&:empty?).uniq
      if normalized.length > MAX_PING_TAGS
        raise invalid("`#{field}` may have at most #{MAX_PING_TAGS} tags (got #{normalized.length}).")
      end

      normalized.each { |tag| assert_tag_text(tag, field) }
    end

    # Check the single `tag` a read filters by. nil means "no filter".
    def assert_tag(tag, field = 'tag')
      return if tag.nil? || UNSET.equal?(tag)
      raise invalid("`#{field}` must be a string.") unless tag.is_a?(String)

      assert_tag_text(normalize_tag(tag), field)
    end

    # A `replace_key` is sent as given: the server does not trim it.
    def assert_replace_key(value, field = 'replace_key')
      return if UNSET.equal?(value)
      raise invalid("`#{field}` must be a string.") unless value.is_a?(String)

      value = as_utf8(value, field)
      return if value.length.between?(1, MAX_REPLACE_KEY_LENGTH) && REPLACE_KEY_PATTERN.match?(value)

      raise invalid("`#{field}` must be 1–#{MAX_REPLACE_KEY_LENGTH} characters: " \
                    'letters, digits, ".", "_", ":" and "-".')
    end

    # The Integer for a Quick Ping slot, or the value unchanged when it is not
    # given. A Float with no fraction (2.0) is accepted and sent as 2, like
    # JavaScript's Number.isInteger.
    def normalize_action_number(value)
      return value if value.nil? || UNSET.equal?(value)

      integer = if value.is_a?(Integer) then value
                elsif value.is_a?(Float) && value.finite? && value == value.floor then value.to_i
                end
      raise invalid('action_number must be an integer 1–16.') unless integer&.between?(1, 16)

      integer
    end

    # Normalize an Idempotency-Key the way the server reads it
    # (RequestIdempotency::keyFrom): trimmed, then 1-255 characters. It travels
    # as a header, so it must also be printable ASCII (space included).
    def normalize_idempotency_key(value, field = 'idempotency_key')
      raise invalid("`#{field}` must be a string.") unless value.is_a?(String)

      key = as_utf8(value, field).sub(SERVER_TRIM_LEADING, '').sub(SERVER_TRIM_TRAILING, '')
      unless key.length.between?(1, MAX_IDEMPOTENCY_KEY_LENGTH) && key.match?(/\A[\x20-\x7E]+\z/)
        raise invalid("`#{field}` must be 1–#{MAX_IDEMPOTENCY_KEY_LENGTH} printable ASCII characters " \
                      '(letters, digits, punctuation or spaces).')
      end

      key
    end

    # The header Hash for an `idempotency_key:` argument, or nil when it was not
    # given. An empty String is refused here (see #optional_idempotency_header
    # for the two senders that read it as "no key").
    def idempotency_header(value)
      return nil if UNSET.equal?(value)

      { 'Idempotency-Key' => normalize_idempotency_key(value) }
    end

    # Handoffs and incoming webhooks have always read "" and nil as "no key".
    def optional_idempotency_header(value)
      return nil if UNSET.equal?(value) || value.nil? || value == ''

      { 'Idempotency-Key' => normalize_idempotency_key(value) }
    end

    # One path segment, as encodeURIComponent writes it. `.` and `..` would be
    # resolved as dot segments and request another route, and an empty segment
    # would collapse the path, so none is accepted.
    def enc(segment)
      raise invalid('A path parameter must be a String.') unless segment.is_a?(String)
      raise invalid('A path parameter may not be empty, `.` or `..`.') if ['', '.', '..'].include?(segment)

      segment.b.gsub(/[^A-Za-z0-9\-_.!~*'()]/n) { |byte| format('%%%02X', byte.ord) }
    end

    # A deep copy for the wire: every Hash key a String (so a body never
    # carries the same key twice as :a and "a") and every String UTF-8. This is
    # applied to every structure a caller hands in.
    def normalize_json(value, code = 'invalid_data')
      case value
      when Hash
        value.each_with_object({}) do |(key, inner), out|
          name = as_utf8(key.to_s, 'key', code)
          raise invalid("The key #{name.inspect} appears twice (as a Symbol and as a String).", code) if out.key?(name)

          out[name] = normalize_json(inner, code)
        end
      when Array then value.map { |inner| normalize_json(inner, code) }
      when String then as_utf8(value, 'value', code)
      when Symbol then value.to_s
      else value
      end
    end

    # Drop the keys whose value is UNSET; keep nil (it is a JSON null).
    def drop_unset(hash)
      hash.reject { |_key, value| UNSET.equal?(value) }
    end
  end
end
