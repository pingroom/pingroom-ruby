# frozen_string_literal: true

require_relative 'errors'
require_relative 'guards'
require_relative 'ping_actions_reserved_labels'

module PingRoom
  # Buttons on a Ping: the reserved `data.actions` key, checked client-side the
  # way App\Support\PingActionRules checks it on the server, so a button the
  # server would refuse fails here, before any request, with the same reason.
  #
  # Pinned by docs/contracts/ping-actions.json (vendored in test/contracts/;
  # test/contract_ping_actions_test.rb replays its limits, labels and URLs).
  # Build buttons with PingRoom::PingAction.open_url and .webhook.
  module PingActions
    MAX_PING_ACTIONS = 3
    PING_ACTION_ID_PATTERN = /\A[a-z0-9_-]{1,24}\z/
    MAX_PING_ACTION_LABEL_LENGTH = 26
    MAX_PING_ACTION_URL_LENGTH = 2048
    MAX_PING_ACTION_BODY_BYTES = 1024
    MAX_PING_ACTION_BODY_KEYS = 10
    # A button can be run only while its Ping is younger than this.
    PING_ACTION_RUN_WINDOW_HOURS = 24
    PING_ACTION_TYPES = %w[open_url webhook].freeze
    PING_ACTION_STYLES = %w[default primary danger].freeze

    ACTION_KEYS = %w[id label type url style body].freeze

    # Last labels that never name a public host (server: NON_PUBLIC_TLDS).
    NON_PUBLIC_TLDS = %w[
      localhost localdomain local internal lan intranet corp home arpa onion test invalid example
    ].freeze

    MESSAGE_PROHIBITED =
      'Buttons (data.actions) can only be sent with an ordinary Ping from an agent or an incoming webhook.'

    LABEL_INVISIBLE_ERROR =
      'A button label may not contain line breaks, control characters or invisible formatting characters.'
    URL_HOSTNAME_ERROR =
      'A button url needs a public hostname such as example.com: no IP address, localhost or internal name.'

    LabelVerdict = Struct.new(:label, :error)
    UrlVerdict = Struct.new(:url, :host, :error)

    # Zero-width (non-)joiners and the emoji tag block are the only invisible
    # formatting characters a label may hold.
    INVISIBLE_FORMAT = /(?![‌‍\u{E0020}-\u{E007F}])\p{Cf}/
    CONTROL_OR_SEPARATOR = /[\p{Cc}\p{Zl}\p{Zp}\p{Co}]/

    ADDRESS_IPV4 = /(?<![\p{L}\p{N}])\p{Nd}{1,3}(?:\.\p{Nd}{1,3}){3}(?![\p{L}\p{N}])/
    ADDRESS_DOMAIN = /(?<![\p{L}\p{N}_-])[\p{L}\p{N}](?:[\p{L}\p{N}-]*[\p{L}\p{N}])?(?:\.[\p{L}\p{N}](?:[\p{L}\p{N}-]*[\p{L}\p{N}])?)*\.(?:\p{L}{2,}|xn--[a-z0-9-]+)(?![\p{L}\p{N}])/ # rubocop:disable Layout/LineLength

    RESERVED = RESERVED_LABELS.to_h { |label| [label, true] }.freeze

    module_function

    # Whether `data` carries the reserved key at all (nil counts as absent, as
    # on the server). Expects a Hash with String keys.
    def actions?(data)
      data.is_a?(Hash) && !data['actions'].nil?
    end

    # The comparison form of a label: compatibility-folded, lowercased, letters,
    # digits and combining marks only. "Pong Back" and "PONG back" are both
    # "pongback".
    def comparison_form(label)
      label.unicode_normalize(:nfkc).downcase.gsub(/[^\p{L}\p{N}\p{M}]+/, '')
    end

    # Whether a label holds anything shaped like a destination: a scheme,
    # "www.", a dotted IPv4 address, or name.tld with an alphabetic or
    # punycode TLD, after compatibility folding and with the ideographic full
    # stops browsers treat as dots.
    def label_looks_like_address?(label)
      folded = label.gsub(/\p{Cf}/, '').unicode_normalize(:nfkc).downcase.gsub(/[。．｡]/, '.')
      return true if folded.include?('://') || folded.include?('www.')
      return true if ADDRESS_IPV4.match?(folded)

      ADDRESS_DOMAIN.match?(folded)
    end

    # Clean one label the way the server does: NFC; refuse every control,
    # private-use, invalid-encoding and invisible formatting character except
    # the zero-width (non-)joiners and the emoji tag block; collapse spaces;
    # trim; then refuse an empty, overlong, address-shaped or reserved label.
    # Returns a LabelVerdict(label, error); `error` is nil when it is valid.
    def clean_label(label)
      return LabelVerdict.new('', 'A button needs a label.') unless label.is_a?(String)

      label = Guards.as_utf8(label, 'label') if label.encoding != Encoding::UTF_8
      # A lone surrogate or a stray byte is not text the server can decode.
      return LabelVerdict.new('', 'A button needs a label.') unless label.valid_encoding?

      cleaned = label.unicode_normalize(:nfc)
      if CONTROL_OR_SEPARATOR.match?(cleaned) || INVISIBLE_FORMAT.match?(cleaned)
        return LabelVerdict.new('', LABEL_INVISIBLE_ERROR)
      end

      cleaned = cleaned.gsub(/\p{Zs}+/, ' ').gsub(/\A +| +\z/, '')
      return LabelVerdict.new('', 'A button needs a label.') if cleaned.empty?

      if cleaned.length > MAX_PING_ACTION_LABEL_LENGTH
        return LabelVerdict.new('', "A button label is at most #{MAX_PING_ACTION_LABEL_LENGTH} characters.")
      end
      if label_looks_like_address?(cleaned)
        return LabelVerdict.new('', 'A button label may not contain a web address, domain name or IP address. ' \
                                    'The app shows where the button goes.')
      end
      if RESERVED.key?(comparison_form(cleaned))
        return LabelVerdict.new('', "That label is one of PingRoom's own buttons. Choose another.")
      end

      LabelVerdict.new(cleaned, nil)
    end

    # A lowercase ASCII hostname of at least two labels whose last label is
    # alphabetic (or punycode) and not a special-use name.
    def public_hostname?(host)
      return false if host.empty? || host.length > 253 || host.end_with?('.')

      labels = host.split('.', -1)
      return false if labels.length < 2
      return false unless labels.all? { |label| label.match?(/\A[a-z0-9](?:[a-z0-9-]{0,61}[a-z0-9])?\z/) }

      tld = labels.last
      tld.match?(/\A(?:[a-z]{2,63}|xn--[a-z0-9-]{1,59})\z/) && !NON_PUBLIC_TLDS.include?(tld)
    end

    # The URL rules for both button types, and the host the server derives:
    # https://, printable ASCII only, a bare hostname as the authority (and a
    # port for a link only), a public hostname. An internationalized domain
    # must arrive as punycode. The server checks a webhook target again when
    # it delivers (DNS, private addresses), which this cannot.
    # Returns a UrlVerdict(url, host, error).
    def url_verdict(url, type)
      refuse = ->(error) { UrlVerdict.new('', '', error) }

      return refuse.call('A button needs a url.') unless url.is_a?(String) && !url.empty?

      url = Guards.as_utf8(url, 'url') if url.encoding != Encoding::UTF_8
      if url.bytesize > MAX_PING_ACTION_URL_LENGTH
        return refuse.call("A button url is at most #{MAX_PING_ACTION_URL_LENGTH} characters.")
      end
      return refuse.call('A button url must start with https://.') unless url.start_with?('https://')
      if !url.match?(/\A[\x21-\x7E]+\z/) || url.include?('\\')
        return refuse.call('A button url may contain only printable ASCII characters: percent-encode the rest, ' \
                           'and give an internationalized domain in its punycode (xn--) form.')
      end

      rest = url[('https://'.length)..]
      stop = rest.index(%r{[/?#]})
      authority = stop ? rest[0, stop] : rest
      match = /\A([A-Za-z0-9.-]+)(?::([0-9]{1,5}))?\z/.match(authority)
      unless match
        return refuse.call('A button url needs a plain hostname: no user name or password, no IP address in brackets.')
      end

      host = match[1].downcase
      port = match[2]
      if port
        if type == 'webhook'
          return refuse.call('A webhook button url cannot name a port: deliveries go to the standard HTTPS port.')
        end
        return refuse.call('A button url has an invalid port.') unless port.to_i.between?(1, 65_535)
      end
      return refuse.call(URL_HOSTNAME_ERROR) unless public_hostname?(host)

      UrlVerdict.new(url, host, nil)
    end

    # A webhook button's `body`: a JSON object of at most 10 top-level keys and
    # 1024 bytes as PHP's escaped json_encode measures it. An object whose keys
    # are exactly "0", "1", ... is a list to the server. Returns the problem as
    # a String, or nil.
    def body_problem(body)
      return 'A webhook button body must be a JSON object.' if !body.is_a?(Hash) || php_list?(body)

      if body.size > MAX_PING_ACTION_BODY_KEYS
        return "A webhook button body takes at most #{MAX_PING_ACTION_BODY_KEYS} keys."
      end

      begin
        encoded = JSON.generate(body)
      rescue JSON::JSONError, EncodingError, TypeError, ArgumentError
        return 'A webhook button body must be valid UTF-8 JSON.'
      end
      if Guards.server_json_byte_length(encoded) > MAX_PING_ACTION_BODY_BYTES
        return "A webhook button body must not exceed #{MAX_PING_ACTION_BODY_BYTES} bytes."
      end

      nil
    end

    # Validate and clean a `data.actions` value as the server's
    # PingActionRules::normalize does. Returns [actions, errors]: `errors` maps
    # a field ("data.actions.1.label") to its refusal and is empty only when
    # every button is valid.
    def normalize(actions)
      return [[], { 'data.actions' => 'Buttons (data.actions) must be a list.' }] unless actions.is_a?(Array)
      if actions.empty? || actions.length > MAX_PING_ACTIONS
        return [[], { 'data.actions' => "A Ping takes 1 to #{MAX_PING_ACTIONS} buttons." }]
      end

      errors = {}
      seen = {}
      normalized = actions.each_with_index.filter_map do |raw, index|
        normalize_one(raw, index, seen, errors)
      end

      errors.empty? ? [normalized, {}] : [[], errors]
    end

    # One button: its normalized Hash, or nil after recording every refusal in
    # `errors` under "data.actions.<index>[.field]".
    def normalize_one(raw, index, seen, errors)
      field = "data.actions.#{index}"
      before = errors.size

      action = raw.is_a?(Hash) ? raw.transform_keys(&:to_s) : nil
      if action.nil? || (!action.empty? && php_list?(action))
        errors[field] = 'Each button must be an object.'
        return nil
      end
      unknown = action.keys - ACTION_KEYS
      unless unknown.empty?
        errors[field] = "Unknown button field: #{unknown.join(', ')}."
        return nil
      end

      id = check_id(action['id'], index, field, seen, errors)
      type = check_type(action['type'], field, errors)
      style = check_style(action['style'], field, errors)
      label = clean_label(action['label'])
      errors["#{field}.label"] = label.error unless label.error.nil?
      url = url_verdict(action['url'], type || 'open_url')
      errors["#{field}.url"] = url.error unless url.error.nil?
      body = check_body(action['body'], type, field, errors)
      return nil if errors.size != before

      { 'id' => id, 'position' => index, 'type' => type, 'label' => label.label, 'style' => style, 'url' => url.url,
        'host' => url.host, 'body' => body.is_a?(Hash) && !body.empty? ? body : nil }
    end

    def check_id(value, index, field, seen, errors)
      id = value.nil? ? "a#{index + 1}" : value
      if !id.is_a?(String) || !PING_ACTION_ID_PATTERN.match?(id)
        errors["#{field}.id"] = 'A button id is 1 to 24 characters: lowercase letters, digits, "-" and "_".'
      elsif seen[id]
        errors["#{field}.id"] = 'Each button on a Ping needs its own id.'
      else
        seen[id] = true
      end
      id
    end

    # The type, or nil after recording the refusal.
    def check_type(type, field, errors)
      return type if type.is_a?(String) && PING_ACTION_TYPES.include?(type)

      errors["#{field}.type"] = 'A button type is open_url or webhook.'
      nil
    end

    def check_style(value, field, errors)
      style = value.nil? ? 'default' : value
      unless style.is_a?(String) && PING_ACTION_STYLES.include?(style)
        errors["#{field}.style"] = 'A button style is default, primary or danger.'
      end
      style
    end

    def check_body(body, type, field, errors)
      return body if body.nil?

      problem = type == 'webhook' ? body_problem(body) : 'Only a webhook button takes a body.'
      errors["#{field}.body"] = problem unless problem.nil?
      body
    end

    # Refuse a `data` whose buttons the server would refuse, naming every
    # field. A no-op without `data.actions`. Expects a Hash with String keys.
    def assert_data(data)
      return unless actions?(data)

      _actions, errors = normalize(data['actions'])
      return if errors.empty?

      raise Error.new("Invalid buttons: #{errors.map { |field, message| "#{field}: #{message}" }.join(' ')}",
                      code: 'invalid_data')
    end

    # Refuse `data.actions` on a route that never carries buttons (a Question,
    # a handoff, an approval, a live-progress stream, a replacement). The
    # server answers 422 there; this says so before the request.
    def refuse_data(data, where)
      return unless actions?(data)

      raise Error.new("#{where} cannot carry buttons. #{MESSAGE_PROHIBITED}", code: 'invalid_data')
    end

    # PHP decodes an object keyed "0", "1", ... in order as a list.
    def php_list?(hash)
      keys = hash.keys.map(&:to_s)
      !keys.empty? && keys.each_with_index.all? { |key, index| key == index.to_s }
    end
  end
end
