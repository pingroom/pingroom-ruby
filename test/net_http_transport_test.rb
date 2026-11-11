# frozen_string_literal: true

require_relative 'test_helper'
require 'socket'

# The default transport against a real socket on 127.0.0.1 (never the network).
class NetHttpTransportTest < Minitest::Test
  # A one-thread-per-connection HTTP/1.1 server. Each request is recorded and
  # the block answers it by writing to the socket.
  class LocalServer
    Seen = Struct.new(:verb, :target, :headers, :body)
    attr_reader :seen, :port

    def initialize(&answer)
      @answer = answer
      @seen = []
      @server = TCPServer.new('127.0.0.1', 0)
      @port = @server.addr[1]
      @threads = []
      @acceptor = Thread.new do
        loop do
          socket = @server.accept
          @threads << Thread.new(socket) { |s| serve(s) }
        rescue IOError, Errno::EBADF
          break
        end
      end
    end

    def url
      "http://127.0.0.1:#{@port}"
    end

    def close
      @server.close
      @threads.each(&:kill)
      @acceptor.kill
    end

    def self.reply(socket, status, headers = {}, body = '')
      lines = ["HTTP/1.1 #{status} X", "Content-Length: #{body.bytesize}", 'Connection: close']
      headers.each { |name, value| lines << "#{name}: #{value}" }
      socket.write("#{lines.join("\r\n")}\r\n\r\n#{body}")
    end

    private

    def serve(socket)
      request_line = socket.gets or return
      method, target, = request_line.split
      headers = {}
      while (line = socket.gets) && line != "\r\n"
        name, value = line.split(':', 2)
        headers[name.downcase] = value.strip
      end
      body = headers['content-length'] ? socket.read(headers['content-length'].to_i) : ''
      @seen << Seen.new(method, target, headers, body)
      @answer.call(socket, @seen.last)
    rescue IOError, SystemCallError
      nil
    ensure
      socket.close unless socket.closed?
    end
  end

  def teardown
    @servers&.each(&:close)
  end

  def serve(&)
    (@servers ||= []) << LocalServer.new(&)
    @servers.last
  end

  def json_reply(body, status = 200, headers = {})
    ->(socket, _seen) { LocalServer.reply(socket, status, { 'Content-Type' => 'application/json' }.merge(headers), JSON.generate(body)) }
  end

  def test_a_real_get_sends_the_headers_and_parses_the_json
    server = serve(&json_reply('id' => 'n1', 'message' => 'hi'))
    client = PingRoom::Client.new(token: TOKEN, base_url: server.url)
    assert_equal({ 'id' => 'n1', 'message' => 'hi' }, client.notifications.get('n1'))
    seen = server.seen.first
    assert_equal 'GET', seen.verb
    assert_equal '/api/agent/notifications/n1', seen.target
    assert_equal "Bearer #{TOKEN}", seen.headers['authorization']
    assert_equal "pingroom-ruby/#{PingRoom::VERSION}", seen.headers['user-agent']
    assert_equal 'application/json', seen.headers['accept']
  end

  def test_a_real_post_sends_the_json_body_and_the_idempotency_key
    server = serve(&json_reply({ 'id' => 'n9', 'message' => 'hi' }, 201))
    client = PingRoom::Client.new(token: TOKEN, base_url: server.url)
    assert_equal 'n9', client.broadcast('AB12', message: 'hi', idempotency_key: 'k 1')['id']
    seen = server.seen.first
    assert_equal 'POST', seen.verb
    assert_equal 'application/json', seen.headers['content-type']
    assert_equal 'k 1', seen.headers['idempotency-key']
    assert_equal({ 'message' => 'hi' }, JSON.parse(seen.body))
  end

  def test_a_redirect_is_refused_and_never_followed_to_another_origin
    collector = serve { |socket, _seen| LocalServer.reply(socket, 200, {}, '{"success":true}') }
    [301, 302, 307, 308].each do |status|
      redirecting = serve do |socket, _seen|
        LocalServer.reply(socket, status, { 'Location' => "#{collector.url}/collect" }, '')
      end
      client = PingRoom::Client.new(token: TOKEN, base_url: redirecting.url)
      assert_error('redirect_refused', status: status) { client.questions.ask('AB12', prompt: 'Ship it?') }
      assert_error('redirect_refused', status: status) do
        client.attachments.upload(content: 'private-attachment', filename: 'notes.txt')
      end
      assert_error('redirect_refused', status: status) do
        PingRoom::Webhook.send_incoming("#{redirecting.url}/hook/fixture-secret", { message: 'private-message' })
      end
      assert_equal 3, redirecting.seen.size
    end
    assert_empty collector.seen, 'nothing was forwarded to the redirect target'
  end

  def test_the_deadline_covers_a_body_that_stalls_after_the_headers
    server = serve do |socket, _seen|
      socket.write("HTTP/1.1 200 OK\r\nContent-Type: application/json\r\nContent-Length: 100\r\n\r\n{")
      sleep 5
    end
    client = PingRoom::Client.new(token: TOKEN, base_url: server.url, timeout: 0.3)
    started = Process.clock_gettime(Process::CLOCK_MONOTONIC)
    error = assert_error('timeout') { client.notifications.get('n1') }
    assert_instance_of PingRoom::TimeoutError, error
    assert_operator Process.clock_gettime(Process::CLOCK_MONOTONIC) - started, :<, 2
  end

  def test_the_deadline_covers_a_server_that_never_answers_and_an_error_body_that_stalls
    server = serve { |_socket, _seen| sleep 5 }
    client = PingRoom::Client.new(token: TOKEN, base_url: server.url, timeout: 0.3)
    assert_error('timeout') { client.notifications.get('n1') }
    stalled_error = serve do |socket, _seen|
      socket.write("HTTP/1.1 503 X\r\nContent-Length: 100\r\n\r\n{")
      sleep 5
    end
    client = PingRoom::Client.new(token: TOKEN, base_url: stalled_error.url, timeout: 0.3)
    assert_error('timeout') { client.attachments.content('att') }
  end

  def test_a_refused_connection_is_a_network_error
    port = TCPServer.open('127.0.0.1', 0) { |s| s.addr[1] }
    client = PingRoom::Client.new(token: TOKEN, base_url: "http://127.0.0.1:#{port}")
    error = assert_error('network_error', status: 0) { client.notifications.get('n1') }
    assert_instance_of PingRoom::NetworkError, error
    refute_includes error.message, TOKEN
  end

  def test_a_dropped_connection_is_a_network_error_and_is_never_retried
    server = serve { |socket, _seen| socket.close }
    client = PingRoom::Client.new(token: TOKEN, base_url: server.url)
    assert_error('network_error') { client.notifications.replace('AB12', 'n1', message: 'm') }
    assert_error('network_error') { client.broadcast('AB12', message: 'm') }
    assert_equal 2, server.seen.size, 'Net::HTTP must not repeat a request on its own'
  end

  def test_an_upload_is_multipart_with_its_own_boundary_and_the_raw_bytes
    server = serve(&json_reply({ 'attachment' => { 'id' => 'att_1', 'filename' => 'brief.pdf' } }, 201))
    client = PingRoom::Client.new(token: TOKEN, base_url: server.url)
    bytes = "%PDF-\x00\xFF\xFE\r\n--not-the-boundary".b
    assert_equal 'att_1', client.attachments.upload(content: bytes, filename: 'brief.pdf',
                                                    content_type: 'application/pdf')['id']
    seen = server.seen.first
    boundary = seen.headers['content-type'][%r{\Amultipart/form-data; boundary=(.+)\z}, 1]
    refute_nil boundary
    expected = "--#{boundary}\r\nContent-Disposition: form-data; name=\"file\"; filename=\"brief.pdf\"\r\n" \
               "Content-Type: application/pdf\r\n\r\n".b + bytes + "\r\n--#{boundary}--\r\n".b
    assert_equal expected, seen.body.b
    assert_equal "Bearer #{TOKEN}", seen.headers['authorization']
  end

  def test_attachment_content_returns_the_raw_response
    server = serve do |socket, _seen|
      LocalServer.reply(socket, 200, { 'Content-Type' => 'application/pdf' }, "%PDF-\xFF".b)
    end
    client = PingRoom::Client.new(token: TOKEN, base_url: server.url)
    response = client.attachments.content('att_1')
    assert_equal 200, response.status
    assert_equal 'application/pdf', response.header('Content-Type')
    assert_equal "%PDF-\xFF".b, response.body.b
    assert_equal '*/*', server.seen.first.headers['accept']
  end

  def test_the_incoming_webhook_sender_over_a_real_socket
    server = serve(&json_reply({ 'success' => true, 'notification_id' => 'n9' }, 201))
    result = PingRoom::Webhook.send_incoming("#{server.url}/api/webhooks/AB12/secret", { message: 'hi' },
                                             idempotency_key: 'k1')
    assert_equal 'n9', result['notification_id']
    seen = server.seen.first
    assert_equal '/api/webhooks/AB12/secret', seen.target
    assert_equal 'k1', seen.headers['idempotency-key']
    assert_nil seen.headers['authorization']
  end
end
