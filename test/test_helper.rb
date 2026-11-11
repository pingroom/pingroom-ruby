# frozen_string_literal: true

$LOAD_PATH.unshift File.expand_path('../lib', __dir__)

require 'minitest/autorun'
require 'json'
require 'uri'
require 'pingroom'

# Everything the tests share: a hand-written transport that records each
# request and answers from a script, a clock that never really sleeps, and
# readers for what a request carried. No test calls the real API.
module TestSupport
  TOKEN = 'agt_live_fixture_credential_5f2c9e'

  # A transport. `script` is a list of answers used in order (the last one
  # repeats), or pass a block `->(request, number)` that returns one. An answer
  # is a PingRoom::Transport::Response, an Exception (raised), or a Hash
  # { status:, body:, headers: } (see #response).
  class FakeTransport
    attr_reader :requests

    def initialize(*script, &handler)
      @script = script
      @handler = handler
      @requests = []
    end

    def call(request)
      @requests << request
      answer = @handler ? @handler.call(request, @requests.size) : @script[[@requests.size, @script.size].min - 1]
      answer = TestSupport.response(**answer) if answer.is_a?(Hash)
      raise answer if answer.is_a?(Exception)

      answer
    end

    def last
      @requests.last
    end
  end

  # A clock whose sleep advances time and nothing else. `at(ms) { ... }` runs a
  # block when time reaches `ms`, in the middle of a sleep, the way a thread
  # cancelling a wait would.
  class FakeClock
    START = 1_700_000_000_000
    attr_reader :sleeps

    def initialize(now = START)
      @now = now
      @sleeps = []
      @events = []
    end

    def now_ms
      @now
    end

    def advance(ms)
      @now += ms
    end

    def at(ms, &block)
      @events << [ms, block]
      @events.sort_by!(&:first)
    end

    def sleep(seconds, cancellation = nil)
      ms = (seconds * 1000).round
      @sleeps << ms
      target = @now + ms
      while (event = @events.first) && event.first <= target
        @events.shift
        @now = [@now, event.first].max
        event.last.call
        return nil if cancellation&.cancelled?
      end
      @now = target
      nil
    end
  end

  module_function

  # A Transport::Response. A Hash/Array body is JSON; a String is sent as is.
  def response(status: 200, body: nil, headers: {})
    text = case body
           when nil then ''
           when String then body
           else JSON.generate(body)
           end
    PingRoom::Transport::Response.new(status, headers.transform_keys { |k| k.to_s.downcase }, text)
  end

  def json_body(request)
    JSON.parse(request.body)
  end

  def uri_of(request)
    URI.parse(request.url)
  end

  def path_of(request)
    uri_of(request).path
  end

  def query_of(request)
    URI.decode_www_form(uri_of(request).query.to_s).to_h
  end

  CLIENT_OPTIONS = %i[base_url timeout user_agent allow_insecure clock].freeze

  # A Client over a FakeTransport; returns [client, transport]. Keyword
  # arguments that are Client options go to the client, any others are one
  # more scripted response ({ status:, body:, headers: }).
  def client(*script, **options, &)
    client_options = options.slice(*CLIENT_OPTIONS)
    inline = options.except(*CLIENT_OPTIONS)
    script += [inline] unless inline.empty?
    transport = FakeTransport.new(*script, &)
    [PingRoom::Client.new(token: TOKEN, transport: transport, **client_options), transport]
  end

  def fixture(name)
    JSON.parse(File.read(File.join(__dir__, 'contracts', name)))
  end

  def error_for(klass = PingRoom::Error)
    yield
    flunk "expected #{klass} to be raised"
  rescue klass => e
    e
  end
end

module Minitest
  class Test
    include TestSupport

    # Run a block with environment variables set, restoring them after.
    def with_env(vars)
      saved = vars.keys.to_h { |key| [key, ENV.fetch(key, nil)] }
      vars.each { |key, value| value.nil? ? ENV.delete(key) : ENV[key] = value }
      yield
    ensure
      saved.each { |key, value| value.nil? ? ENV.delete(key) : ENV[key] = value }
    end

    def assert_error(code, status: nil, &block)
      error = error_for(PingRoom::Error, &block)
      if code.nil?
        assert_nil error.code, "#{error.class}: #{error.message}"
      else
        assert_equal code, error.code, "#{error.class}: #{error.message}"
      end
      assert_equal status, error.status unless status.nil?
      error
    end
  end
end
