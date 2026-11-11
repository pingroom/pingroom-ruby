# frozen_string_literal: true

require_relative 'test_helper'

# Runs the SDK's real guards against test/contracts/structured-ping-vectors.json.
#
# Laravel writes that file (docs/contracts/structured-ping-vectors.json in the
# PingRoom workspace): every vector is an input plus the verdict the real server
# gave it. This SDK re-implements those rules by hand, and each has been wrong
# in a client before: the 8 KB `data` cap measured in UTF-8, an idempotency key
# accepted but never sent, a link label counted in UTF-16 units.
#
# Everything goes through the public methods with a recording transport, so the
# test follows the key and the data all the way to the wire.
class ContractStructuredPingVectorsTest < Minitest::Test
  FIXTURE = TestSupport.fixture('structured-ping-vectors.json')
  REGENERATE = FIXTURE['regenerate']
  HOOK = 'https://example.test/webhooks/room/secret'

  # Where this SDK and the server disagree TODAY, asserted exactly: a new
  # disagreement fails the test, and so does a fixed one still listed here. The
  # TypeScript SDK pins the very same entries.
  KNOWN_DRIFT = {
    # TrimStrings / ConvertEmptyStringsToNull run on the server before the 8 KB
    # rule, so "" is measured as null (4 bytes) and surrounding whitespace is
    # not measured. The SDK measures the data as sent.
    measure: [
      { id: 'empty-string-becomes-null', check: 'serverBytes', client: 22, server: 24 },
      { id: 'empty-string-null-expansion-at-limit', check: 'serverBytes', client: 8192, server: 8194 },
      { id: 'padded-string-is-trimmed', check: 'serverBytes', client: 29, server: 23 }
    ],
    # Verdicts that differ, for every sender that takes `data`.
    data: [
      # The server decodes {"0":..,"1":..} to a PHP list and refuses it as one.
      { id: 'numeric-keys-look-like-list', check: 'accepted', client: true, server: false },
      # The empty string becomes null before the 8 KB rule runs: 8192 bytes as
      # sent, 8194 as measured.
      { id: 'empty-string-null-expansion-at-limit', check: 'accepted', client: true, server: false }
    ],
    # The server accepts any bytes and counts code points. The SDK narrows the
    # key to printable ASCII on purpose, because it travels as an HTTP header.
    # Each of these is "the server would accept it, the SDK refuses it"; none is
    # the other way round.
    idempotency_key: %w[form-feed-edges nbsp-edges non-ascii-persian non-ascii-latin1 persian-130-chars
                        emoji-255-chars inner-control-char inner-tab inner-del]
                     .map { |id| { id: id, check: 'accepted', client: false, server: true } },
    # Handoffs and incoming webhooks read "" as "no key": the request goes out
    # with no Idempotency-Key at all, where the server would have said 422.
    idempotency_key_by_sender: {
      'handoffs.request_ack' => [{ id: 'empty', check: 'accepted', client: 'sent without the key', server: false }],
      'Webhook.send_incoming' => [{ id: 'empty', check: 'accepted', client: 'sent without the key', server: false }]
    },
    button_label: []
  }.freeze

  SENDERS = {
    'broadcast' => ->(transport, extra) { PingRoom::Client.new(token: TOKEN, transport: transport).broadcast('AB12', message: 'hi', **extra) },
    'handoffs.request_ack' => lambda { |transport, extra|
      PingRoom::Client.new(token: TOKEN, transport: transport).handoffs.request_ack(prompt: 'hi', **extra)
    },
    'approvals.request' => lambda { |transport, extra|
      PingRoom::Client.new(token: TOKEN, transport: transport).approvals.request('AB12', question: 'Ship?', **extra)
    },
    'questions.ask' => lambda { |transport, extra|
      PingRoom::Client.new(token: TOKEN, transport: transport).questions.ask('AB12', prompt: 'Ship?', **extra)
    },
    'live.push' => lambda { |transport, extra|
      PingRoom::Client.new(token: TOKEN, transport: transport).live.push('AB12', { correlation_id: 'c1', live_status: { state: 'running', message: 'x' }, **extra })
    },
    'Webhook.send_incoming' => lambda { |transport, extra|
      PingRoom::Webhook.send_incoming(HOOK, { message: 'hi' }.merge(extra.slice(:data)), transport: transport,
                                                                                         **extra.slice(:idempotency_key).transform_keys(&:to_sym))
    }
  }.freeze
  DATA_SENDERS = SENDERS.keys.freeze
  KEY_SENDERS = %w[broadcast handoffs.request_ack approvals.request questions.ask Webhook.send_incoming].freeze

  def attempt(name, extra)
    transport = FakeTransport.new(status: 201, body: { 'id' => 'x', 'state' => 'pending', 'success' => true })
    begin
      SENDERS.fetch(name).call(transport, extra)
    rescue PingRoom::Error => e
      assert_empty transport.requests, "#{name}: refused locally but a request was made anyway"
      return { sent: false, error: e }
    end
    assert_equal 1, transport.requests.size, "#{name}: expected exactly one request"
    { sent: true, request: transport.last }
  end

  def data_reason(error)
    return "unknown: #{error.code} #{error.message}" unless error.code == 'invalid_data'

    case error.message
    when /at most 25 keys/ then 'too_many_keys'
    when /too large/ then 'too_large'
    when /JSON object/ then 'not_object'
    else "unknown: #{error.message}"
    end
  end

  def test_the_fixture_is_the_shape_this_test_reads
    assert_equal 'structured-ping-vectors', FIXTURE['contract']
    assert_equal 1, FIXTURE['version']
    assert_equal({ 'dataMaxBytes' => 8192, 'dataMaxKeys' => 25, 'idempotencyKeyMaxCodePoints' => 255,
                   'buttonLabelMaxCodePoints' => 26 }, FIXTURE['limits'])
    %w[data idempotencyKey buttonLabel].each { |section| assert_operator FIXTURE[section].size, :>, 5, section }
    assert_equal PingRoom::Guards::MAX_DATA_BYTES, FIXTURE['limits']['dataMaxBytes']
    assert_equal PingRoom::Guards::MAX_DATA_KEYS, FIXTURE['limits']['dataMaxKeys']
    assert_equal PingRoom::Guards::MAX_IDEMPOTENCY_KEY_LENGTH, FIXTURE['limits']['idempotencyKeyMaxCodePoints']
    assert_equal PingRoom::LINK_PING_LABEL_MAX, FIXTURE['limits']['buttonLabelMaxCodePoints']
  end

  def test_data_the_sdk_measures_every_vector_the_way_the_server_does
    observed = FIXTURE['data'].filter_map do |vector|
      next if vector['serverBytes'].nil?

      bytes = PingRoom::Guards.server_json_byte_length(JSON.generate(vector['data']))
      if bytes != vector['serverBytes']
        { id: vector['id'], check: 'serverBytes', client: bytes, server: vector['serverBytes'] }
      end
    end
    assert_equal KNOWN_DRIFT[:measure], observed, "unexpected SDK/server disagreement on the byte count. #{REGENERATE}"
  end

  def test_data_every_public_method_that_takes_data_agrees_with_the_server_on_every_vector
    observed = []
    DATA_SENDERS.each do |name|
      FIXTURE['data'].each do |vector|
        result = attempt(name, data: vector['data'])
        if result[:sent] != vector['accepted']
          observed << { sender: name, id: vector['id'], check: 'accepted', client: result[:sent], server: vector['accepted'] }
        elsif result[:sent]
          assert_equal vector['data'], JSON.parse(result[:request].body)['data'], "#{name} #{vector['id']}: data changed on the wire"
        else
          reason = data_reason(result[:error])
          assert_includes vector['reasons'], reason, "#{name} #{vector['id']}: refused as #{reason}; the server's reasons are #{vector['reasons']}. #{REGENERATE}"
        end
      end
    end
    expected = DATA_SENDERS.flat_map { |sender| KNOWN_DRIFT[:data].map { |entry| { sender: sender }.merge(entry) } }
    assert_equal expected, observed, "unexpected SDK/server disagreement on data. #{REGENERATE}"
  end

  def test_idempotency_key_every_method_that_takes_one_agrees_with_the_server_and_sends_the_trimmed_key
    observed = []
    KEY_SENDERS.each do |name|
      FIXTURE['idempotencyKey'].each do |vector|
        result = attempt(name, idempotency_key: vector['key'])
        unless result[:sent]
          # A key the SDK refuses must be a typed error, never a network failure.
          assert_equal 'invalid_request', result[:error].code, "#{name} #{vector['id']}"
          assert_match(/idempotency_key/, result[:error].message, "#{name} #{vector['id']}")
        end
        header = result[:sent] ? result[:request].headers['Idempotency-Key'] : nil
        client = if !result[:sent] then false
                 elsif header.nil? then 'sent without the key'
                 else true
                 end
        if client != vector['accepted']
          observed << { sender: name, id: vector['id'], check: 'accepted', client: client, server: vector['accepted'] }
        elsif client == true && header != vector['trimmed']
          observed << { sender: name, id: vector['id'], check: 'trimmed', client: header, server: vector['trimmed'] }
        end
      end
    end

    position = ->(id) { FIXTURE['idempotencyKey'].index { |vector| vector['id'] == id } }
    expected = KEY_SENDERS.flat_map do |sender|
      (KNOWN_DRIFT[:idempotency_key] + (KNOWN_DRIFT[:idempotency_key_by_sender][sender] || []))
        .sort_by { |entry| position.call(entry[:id]) }.map { |entry| { sender: sender }.merge(entry) }
    end
    assert_equal expected, observed, "unexpected SDK/server disagreement on Idempotency-Key. #{REGENERATE}"
  end

  def test_button_label_link_ping_counts_code_points_like_the_server
    observed = []
    FIXTURE['buttonLabel'].each do |vector|
      accepted = true
      built = nil
      begin
        built = PingRoom.link_ping(url: 'https://example.com/build/512', button_label: vector['label'])
      rescue ArgumentError
        accepted = false
      end
      if accepted != vector['accepted']
        observed << { id: vector['id'], check: 'accepted', client: accepted, server: vector['accepted'] }
      elsif accepted
        assert_equal vector['label'], built['button_label'], "#{vector['id']}: label changed"
      end
    end
    assert_equal KNOWN_DRIFT[:button_label], observed, "unexpected SDK/server disagreement on button_label. #{REGENERATE}"
  end
end
