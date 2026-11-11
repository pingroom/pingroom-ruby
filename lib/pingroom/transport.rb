# frozen_string_literal: true

require 'net/http'
require 'openssl'
require 'timeout'
require 'uri'
require_relative 'errors'
require_relative 'secret'

module PingRoom
  # The seam between the client and the network. A transport is any object
  # that answers `call(request)` with a Transport::Response, raising
  # PingRoom::Error (TimeoutError, NetworkError) or any StandardError (read as
  # a network failure) when it cannot. Pass one to Client.new as `transport:`;
  # the tests use a hand-written one and never touch the network.
  module Transport
    # `headers` carries the real Authorization header, so #inspect hides it.
    # `timeout` is the whole-request deadline in seconds.
    Request = Struct.new(:http_method, :url, :headers, :body, :timeout) do
      def inspect
        shown = headers.to_h { |name, value| [name, name.casecmp?('authorization') ? Secret::REDACTED : value] }
        size = body.nil? ? 'nil' : "#{body.bytesize} bytes"
        "#<PingRoom::Transport::Request #{http_method} #{url} headers=#{shown.inspect} body=#{size}>"
      end
      alias_method :to_s, :inspect
    end

    # `headers` is a Hash with lower-case String keys; `body` is the raw bytes.
    Response = Struct.new(:status, :headers, :body) do
      def ok?
        status.between?(200, 299)
      end

      # A header's value, whatever the case of its name.
      def header(name)
        headers.find { |key, _| key.to_s.casecmp?(name.to_s) }&.last
      end
    end

    # Every request goes out without following redirects, and any 3xx is
    # refused: a 307/308 would replay pairing secrets, uploaded bytes or a
    # webhook body to whatever origin `Location` names, and the bearer token
    # with it. The refusal does not depend on where Location points.
    def self.refuse_redirect!(response)
      return unless response.status >= 300 && response.status < 400

      raise Error.new('Refusing to follow a redirect; credentials and request bodies are never forwarded.',
                      code: 'redirect_refused', status: response.status)
    end

    # Raised inside the request thread when the whole-request deadline passes.
    # Not a StandardError, so nothing in Net::HTTP can swallow it.
    class DeadlineExceeded < Exception; end # rubocop:disable Lint/InheritException

    # The default transport: Net::HTTP. It never follows a redirect (Net::HTTP
    # does not) and never retries (max_retries is 0), so one call is one request.
    # The deadline covers connecting, sending and reading the whole body.
    class NetHttp
      NETWORK_ERRORS = [
        SocketError, SystemCallError, IOError, EOFError, OpenSSL::SSL::SSLError,
        Net::ProtocolError, Net::HTTPBadResponse, Net::HTTPHeaderSyntaxError
      ].freeze
      TIMEOUT_ERRORS = [Net::OpenTimeout, Net::ReadTimeout, Net::WriteTimeout].freeze

      def call(request)
        uri = URI.parse(request.url)
        Timeout.timeout(request.timeout, DeadlineExceeded) { perform(request, uri) }
      rescue DeadlineExceeded, *TIMEOUT_ERRORS
        raise TimeoutError
      rescue *NETWORK_ERRORS => e
        raise NetworkError, "Network request failed: #{e.message}"
      end

      private

      def perform(request, uri)
        http = Net::HTTP.new(uri.hostname, uri.port)
        http.use_ssl = uri.scheme == 'https'
        http.open_timeout = http.read_timeout = http.write_timeout = request.timeout
        http.max_retries = 0
        http.start do |connection|
          response = connection.request(build(request, uri))
          headers = {}
          response.each_header { |name, value| headers[name.downcase] = value }
          Response.new(response.code.to_i, headers, response.body.to_s)
        end
      end

      def build(request, uri)
        klass = Net::HTTP.const_get(request.http_method.to_s.capitalize)
        built = klass.new(uri.request_uri)
        request.headers.each { |name, value| built[name] = value }
        built.body = request.body if request.body
        built
      end
    end
  end
end
