# frozen_string_literal: true

require 'json'
require_relative 'clock'
require_relative 'errors'
require_relative 'guards'
require_relative 'secret'
require_relative 'transport'
require_relative 'url'
require_relative 'version'

module PingRoom
  # The authenticated request layer under every namespace. It holds the token
  # privately, enforces https for credentialed traffic, applies a deadline,
  # refuses every redirect, and maps non-2xx responses to a PingRoom::Error.
  # The token is never written into an error, a log line or an inspect string.
  class HttpClient
    DEFAULT_TIMEOUT = 30

    # Passed as `json:` to say "no body". `json: nil` is a JSON null body.
    NO_BODY = Object.new.freeze

    attr_reader :base_url, :clock

    def initialize(base_url:, token: nil, timeout: nil, transport: nil, user_agent: nil, allow_insecure: false,
                   clock: nil)
      @base_url = Url.normalize_base(Url.assert_secure(base_url, allow_insecure))
      @token = Secret.new(token)
      @timeout = timeout.nil? ? DEFAULT_TIMEOUT : timeout
      unless @timeout.is_a?(Numeric) && @timeout.positive?
        raise ArgumentError, "timeout must be a positive number of seconds, got #{timeout.inspect}"
      end

      @transport = transport || Transport::NetHttp.new
      raise ArgumentError, 'transport must respond to #call' unless @transport.respond_to?(:call)

      @user_agent = user_agent.nil? || user_agent.empty? ? "pingroom-ruby/#{VERSION}" : user_agent
      @clock = clock || SystemClock.new
    end

    def token=(token)
      @token = Secret.new(token)
    end

    def token
      @token.reveal
    end

    # What a logger or a debugger sees: the API origin, never the credential.
    def to_h
      { base_url: @base_url, token: @token.empty? ? nil : Secret::REDACTED }
    end

    def inspect
      "#<#{self.class.name} base_url=#{@base_url.inspect} token=#{@token.inspect}>"
    end
    alias_method :to_s, :inspect

    def pretty_print(queue)
      queue.text(inspect)
    end

    # One JSON request. Returns the parsed body (nil for a 204 or an empty
    # one). `query` entries that are nil are left out.
    def request(method, path, query: nil, json: NO_BODY, body: nil, content_type: nil, headers: nil, auth: true,
                timeout: nil)
      send_request(method, path, query: query, json: json, body: body, content_type: content_type, headers: headers,
                                 auth: auth, timeout: timeout) { |response| parse(response) }
    end

    # The undecoded Transport::Response, for endpoints that return bytes
    # rather than JSON. A non-2xx still raises, so callers never read an error
    # body as if it were content.
    def raw(method, path, query: nil, headers: nil, auth: true, timeout: nil)
      merged = { 'Accept' => '*/*' }.merge(headers || {})
      send_request(method, path, query: query, headers: merged, auth: auth, timeout: timeout) do |response|
        parse(response) unless response.ok?
        response
      end
    end

    private

    def send_request(method, path, query: nil, json: NO_BODY, body: nil, content_type: nil, headers: nil, auth: true,
                     timeout: nil)
      url = build_url(path, query)

      request_headers = { 'Accept' => 'application/json', 'User-Agent' => @user_agent }.merge(headers || {})
      if auth
        if @token.empty?
          raise Error.new('This call requires an agent token. Pass `token:` to the client or call #token=.',
                          code: 'no_token')
        end
        request_headers['Authorization'] = "Bearer #{@token.reveal}"
      end

      payload = nil
      if !body.nil?
        # A multipart body: its Content-Type carries the boundary.
        payload = body
        request_headers['Content-Type'] = content_type
      elsif !NO_BODY.equal?(json)
        request_headers['Content-Type'] = 'application/json'
        payload = encode_json(json)
      end

      response = transmit(Transport::Request.new(method.to_s.upcase, url, request_headers, payload, timeout || @timeout))
      Transport.refuse_redirect!(response)
      yield response
    end

    def transmit(request)
      response = @transport.call(request)
      unless response.respond_to?(:status) && response.status.is_a?(Integer) && response.respond_to?(:headers)
        raise Error.new('The transport returned something that is not a PingRoom::Transport::Response.',
                        code: 'invalid_response')
      end

      response
    rescue Error
      raise
    rescue StandardError => e
      raise NetworkError, "Network request failed: #{scrub(e.message)}"
    end

    # A message that never carries the token, whatever a transport put in it.
    def scrub(message)
      secret = @token.reveal
      secret && !secret.empty? ? message.to_s.gsub(secret) { Secret::REDACTED } : message.to_s
    end

    # Every call is relative to the base URL the token was configured for. An
    # absolute URL would carry the Bearer token to another origin unchecked.
    def build_url(path, query)
      if path.match?(/\A[a-z][a-z\d+.-]*:/i)
        raise Error.new('Request paths must be relative to the API base URL.', code: 'invalid_request')
      end

      full = @base_url + (path.start_with?('/') ? path : "/#{path}")
      encoded = encode_query(query)
      encoded.empty? ? full : "#{full}?#{encoded}"
    end

    # application/x-www-form-urlencoded, as URLSearchParams writes it (a space
    # is "+"). nil is left out; a whole Float prints as an integer.
    def encode_query(query)
      return '' if query.nil?

      pairs = query.compact.map { |key, value| [key.to_s, query_value(value)] }
      URI.encode_www_form(pairs)
    end

    def query_value(value)
      value.is_a?(Float) && value.finite? && value == value.floor ? value.to_i.to_s : value.to_s
    end

    def encode_json(value)
      Guards.generate_json(Guards.normalize_json(value, 'invalid_request'), Guards::ENCODE_ERROR, 'invalid_request')
    end

    def parse(response)
      return nil if response.status == 204

      text = response.body.to_s.dup.force_encoding(Encoding::UTF_8).scrub
      json = nil
      unless Guards.js_trim(text).empty?
        begin
          json = JSON.parse(text)
        rescue JSON::ParserError
          # A non-JSON error stays text for the error mapping below; a
          # non-JSON success is a proxy's page, not data.
          raise Error.invalid_response(response.status, 'a JSON body', text) if response.ok?

          json = text
        end
      end
      raise Error.from_response(response.status, json, response.headers) unless response.ok?

      json
    end
  end
end
