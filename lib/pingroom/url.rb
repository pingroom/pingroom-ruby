# frozen_string_literal: true

require_relative 'errors'

module PingRoom
  # URL handling shared by the client and the incoming-webhook sender: the
  # https rule, a base URL normalised the way the TypeScript SDK does, and the
  # redaction of a webhook URL (its path carries the secret) out of messages.
  module Url
    DEFAULT_PORTS = { 'http' => 80, 'https' => 443 }.freeze

    # A parsed absolute URL. `port` is nil for the scheme's default port.
    Parsed = Struct.new(:scheme, :host, :port, :userinfo, :path, :query, :fragment) do
      def origin
        "#{scheme}://#{host_with_port}"
      end

      def host_with_port
        port ? "#{host}:#{port}" : host
      end

      def path_and_query
        "#{path}#{"?#{query}" if query}"
      end

      # The URL as sent: origin, path (or "/"), query. No fragment, no userinfo.
      def to_s
        "#{origin}#{path.empty? ? '/' : path}#{"?#{query}" if query}"
      end
    end

    module_function

    def loopback_host?(hostname)
      host = hostname.downcase.sub(/\A\[/, '').sub(/\]\z/, '')
      ['localhost', '127.0.0.1', '::1'].include?(host) || host.end_with?('.localhost')
    end

    # Characters a URL may not carry raw: control characters, space, non-ASCII
    # and the ones RFC 3986 leaves out. They are percent-encoded; an existing
    # %XX is left alone.
    def percent_encode_unsafe(text)
      text.b.gsub(/[^\x21-\x7E]|["<>\\^`{|}]/n) { |byte| format('%%%02X', byte.ord) }
    end

    # Parse an absolute URL leniently, the way a browser does: surrounding
    # whitespace is ignored, characters a URL may not carry are encoded, the
    # host is lowercased. Returns nil when it is not an absolute URL.
    def parse(raw)
      return nil unless raw.is_a?(String)

      text = raw.dup.force_encoding(Encoding::UTF_8)
      return nil unless text.valid_encoding?

      text = text.gsub(/\A[\u0000- ]+|[\u0000- ]+\z/, '').delete("\t\n\r")
      match = %r{\A([A-Za-z][A-Za-z0-9+.-]*):[/\\]*([^/\\?#]*)([^?#]*)(?:\?([^#]*))?(?:#(.*))?\z}m.match(text)
      return nil unless match

      scheme = match[1].downcase
      authority = match[2]
      userinfo = nil
      if (at = authority.rindex('@'))
        userinfo = authority[0, at]
        authority = authority[(at + 1)..]
      end
      host_match = /\A(\[[0-9A-Fa-f:.]+\]|[^:\[\]]*)(?::([0-9]*))?\z/.match(authority)
      return nil unless host_match && !host_match[1].empty?

      port = host_match[2].nil? || host_match[2].empty? ? nil : host_match[2].to_i
      return nil if port && port > 65_535

      Parsed.new(
        scheme, percent_encode_unsafe(host_match[1].downcase), port == DEFAULT_PORTS[scheme] ? nil : port,
        userinfo, percent_encode_unsafe(match[3].tr('\\', '/')),
        match[4] && percent_encode_unsafe(match[4]), match[5]
      )
    end

    # Refuse to carry a bearer credential over plain http to a non-loopback
    # host: a token on the wire over http is a token leaked. https always
    # passes; http is allowed only to loopback dev hosts, or anywhere when
    # `allow_insecure` is set. Returns the Parsed URL.
    def assert_secure(raw, allow_insecure)
      url = parse(raw)
      # Never echo the input: an incoming-webhook URL carries its secret in the
      # path, and error messages end up in logs.
      raise Error.new('Invalid URL (value withheld because it may contain a secret).', code: 'invalid_url') if url.nil?
      return url if url.scheme == 'https'
      return url if url.scheme == 'http' && (allow_insecure || loopback_host?(url.host))

      raise Error.new(
        "Refusing to send credentials over an insecure URL (#{url.scheme}://#{url.host_with_port}). " \
        'Use https, or pass allow_insecure: true for trusted local development.',
        code: 'insecure_url'
      )
    end

    # The base URL as the client joins paths onto it: origin plus any path
    # prefix, one trailing slash dropped, no query and no credentials.
    def normalize_base(url)
      "#{url.origin}#{url.path}".sub(%r{/\z}, '')
    end

    # Strip a URL out of an error message, keeping only its origin. An
    # incoming-webhook URL carries its secret in the path.
    def redact_in_message(message, url, raw_url)
      withheld = "#{url.origin}/[redacted]"
      out = message.dup
      [raw_url, url.to_s].each do |full|
        out = out.gsub(full) { withheld } if full && !full.empty?
      end
      ["#{url.path}#{"?#{url.query}" if url.query}#{"##{url.fragment}" if url.fragment}", url.path].each do |tail|
        out = out.gsub(tail) { '/[redacted]' } if tail.length > 1
      end
      out
    end
  end
end
