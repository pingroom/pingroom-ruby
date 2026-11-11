# frozen_string_literal: true

require_relative 'test_helper'

# Request shapes from sdk/test/questions.test.mjs, handoffs.test.mjs,
# approvals-wait.test.mjs and client-hardening.test.mjs.
class HumanInTheLoopTest < Minitest::Test
  # ---- questions ---------------------------------------------------------

  def test_questions_ask_posts_to_the_room_questions_path
    client, transport = client(status: 201, body: { 'id' => 'q1', 'kind' => 'question', 'state' => 'pending' })
    q = client.questions.ask('ab12', prompt: 'Deploy?', options: %w[ship hold], responder_scope: 'room', ttl: 600,
                                     correlation_id: 'd-1', attachment_ids: %w[att_1 att_2 att_3 att_4],
                                     idempotency_key: 'deploy-1.4.0-environment')
    assert_equal 'q1', q['id']
    request = transport.last
    assert_equal 'POST', request.http_method
    assert_equal '/api/agent/rooms/ab12/questions', path_of(request)
    assert_equal({ 'prompt' => 'Deploy?', 'options' => %w[ship hold], 'responder_scope' => 'room', 'ttl' => 600,
                   'correlation_id' => 'd-1', 'attachment_ids' => %w[att_1 att_2 att_3 att_4] }, json_body(request))
    assert_equal 'deploy-1.4.0-environment', request.headers['Idempotency-Key']
  end

  def test_questions_ask_sends_every_field_and_option_hashes
    client, transport = client(status: 201, body: { 'id' => 'q1' })
    client.questions.ask('ab12', prompt: 'Which?', context: 'build 9', text_input: { placeholder: 'why', max_length: 30 },
                                 options: [{ value: 'prod', label: 'Production', style: 'primary' }, 'staging'],
                                 target_user_id: 'u-1', responder_scope: 'direct', resolution_policy: 'first',
                                 data: { a: 1 }, reply_to: 'r', ttl: 30)
    assert_equal(
      { 'prompt' => 'Which?', 'context' => 'build 9', 'options' => [{ 'value' => 'prod', 'label' => 'Production', 'style' => 'primary' }, 'staging'],
        'text_input' => { 'placeholder' => 'why', 'max_length' => 30 }, 'responder_scope' => 'direct',
        'resolution_policy' => 'first', 'target_user_id' => 'u-1', 'ttl' => 30, 'data' => { 'a' => 1 }, 'reply_to' => 'r' },
      json_body(transport.last)
    )
  end

  def test_questions_ask_validations
    client, transport = client(status: 201, body: { 'id' => 'q1' })
    assert_error('invalid_request') { client.questions.ask('ab12', prompt: '') }
    assert_error('invalid_data') { client.questions.ask('ab12', prompt: 'x', data: [1]) }
    error = assert_error('invalid_data') { client.questions.ask('ab12', prompt: 'x', data: { actions: [{}] }) }
    assert_match(/A Question cannot carry buttons/, error.message)
    assert_error('invalid_request') { client.questions.ask('ab12', prompt: 'x', idempotency_key: '') }
    assert_empty transport.requests
  end

  def test_a_poll_is_options_only
    client, transport = client(status: 201, body: { 'id' => 'q1' })
    assert_error('invalid_request') { client.questions.ask('ab12', prompt: 'x', resolution_policy: 'all', responder_scope: 'direct') }
    assert_error('invalid_request') { client.questions.ask('ab12', prompt: 'x', resolution_policy: 'all', target_user_id: 'u') }
    assert_error('invalid_request') { client.questions.ask('ab12', prompt: 'x', resolution_policy: 'all', text_input: {}) }
    assert_empty transport.requests
    client.questions.ask('ab12', prompt: 'x', resolution_policy: 'all', options: %w[a b], text_input: nil, target_user_id: '')
    client.questions.ask('ab12', prompt: 'x', resolution_policy: 'first', responder_scope: 'direct', target_user_id: 'u')
    assert_equal 2, transport.requests.size
  end

  def test_questions_get_list_cancel_wait
    client, transport = client(status: 200, body: { 'questions' => [{ 'id' => 'q1' }] })
    assert_equal [{ 'id' => 'q1' }], client.questions.list(state: 'pending')
    assert_equal({ 'state' => 'pending' }, query_of(transport.last))
    client.questions.list
    assert_equal({}, query_of(transport.last))
    client, = client(status: 200, body: {})
    assert_equal [], client.questions.list

    client, transport = client(status: 200, body: { 'id' => 'q1', 'state' => 'cancelled' })
    client.questions.cancel('q1')
    assert_equal 'POST', transport.last.http_method
    assert_equal '/api/agent/questions/q1/cancel', path_of(transport.last)
    assert_equal '{}', transport.last.body
    client.questions.get('q1')
    assert_equal ['GET', '/api/agent/questions/q1'], [transport.last.http_method, path_of(transport.last)]
    client.questions.wait('q1', timeout: 3)
    assert_equal '/api/agent/questions/q1/wait', path_of(transport.last)
    assert_equal({ 'timeout' => '3' }, query_of(transport.last))
    assert_equal 13, transport.last.timeout
  end

  # ---- approvals ---------------------------------------------------------

  def test_approvals_request_posts_and_puts_the_key_in_the_header
    client, transport = client(status: 201, body: { 'id' => 'appr-1', 'status' => 'pending' })
    client.approvals.request('AB12', question: 'Ship release 1.4.0?', title: 'Release', options: ['Ship it', 'Hold'],
                                     correlation_id: 'deploy-1.4.0', data: { v: 1 }, ttl: 900,
                                     idempotency_key: 'deploy-1.4.0-approval')
    request = transport.last
    assert_equal '/api/agent/rooms/AB12/approvals', path_of(request)
    assert_equal({ 'question' => 'Ship release 1.4.0?', 'title' => 'Release', 'options' => ['Ship it', 'Hold'],
                   'correlation_id' => 'deploy-1.4.0', 'data' => { 'v' => 1 }, 'ttl' => 900 }, json_body(request))
    assert_equal 'deploy-1.4.0-approval', request.headers['Idempotency-Key']
    client.approvals.request('AB12', question: 'Ship it?')
    assert_equal({ 'question' => 'Ship it?' }, json_body(transport.last))
    refute transport.last.headers.key?('Idempotency-Key')
  end

  def test_approvals_validations_get_and_wait
    client, transport = client(status: 200, body: { 'id' => 'a1' })
    assert_error('invalid_request') { client.approvals.request('AB12', question: ' ') }
    assert_error('invalid_data') { client.approvals.request('AB12', question: 'x', data: { actions: [{}] }) }
    assert_empty transport.requests
    client.approvals.get('a1')
    assert_equal '/api/agent/approvals/a1', path_of(transport.last)
    client.approvals.wait('a1', timeout: 0)
    assert_equal '/api/agent/approvals/a1/wait', path_of(transport.last)
    assert_equal({ 'timeout' => '0' }, query_of(transport.last))
  end

  # ---- handoffs ----------------------------------------------------------

  def test_request_ack_posts_a_direct_ack_handoff_with_the_idempotency_header
    client, transport = client(status: 201, body: { 'id' => 'h1', 'kind' => 'ack', 'state' => 'open', 'delivery_state' => 'enqueued' })
    handoff = client.handoffs.request_ack(prompt: 'Ack me', expires_in: 600, correlation_id: 'deploy-1',
                                          data: { commit: 'abc' }, idempotency_key: 'idem-1')
    assert_equal 'enqueued', handoff['delivery_state']
    request = transport.last
    assert_equal '/api/agent/handoffs', path_of(request)
    assert_equal 'idem-1', request.headers['Idempotency-Key']
    assert_equal({ 'kind' => 'ack', 'prompt' => 'Ack me', 'audience' => { 'type' => 'direct', 'user_id' => 'me' },
                   'expires_in' => 600, 'correlation_id' => 'deploy-1', 'data' => { 'commit' => 'abc' } },
                 json_body(request))
  end

  def test_request_ack_target_urgency_reply_to_and_no_key_when_omitted
    client, transport = client(status: 201, body: { 'id' => 'h2' })
    client.handoffs.request_ack(prompt: 'hi', target: 'user-uuid-9', urgency: 'passive', reply_to: 'r-1')
    assert_nil transport.last.headers['Idempotency-Key']
    assert_equal({ 'type' => 'direct', 'user_id' => 'user-uuid-9' }, json_body(transport.last)['audience'])
    assert_equal 'passive', json_body(transport.last)['urgency']
    assert_equal 'r-1', json_body(transport.last)['reply_to']
    client.handoffs.request_ack(prompt: 'hi', target: nil)
    assert_equal 'me', json_body(transport.last)['audience']['user_id']
  end

  def test_handoffs_read_an_empty_key_as_no_key_but_refuse_a_bad_one
    client, transport = client(status: 201, body: { 'id' => 'h2' })
    client.handoffs.request_ack(prompt: 'hi', idempotency_key: '')
    client.handoffs.request_ack(prompt: 'hi', idempotency_key: nil)
    client.handoffs.request_ack(prompt: 'hi', idempotency_key: ' deploy 42 ')
    assert_equal [nil, nil, 'deploy 42'], transport.requests.map { |r| r.headers['Idempotency-Key'] }
    ['deploy-✅', 'k' * 256, '   '].each do |key|
      assert_error('invalid_request') { client.handoffs.request_ack(prompt: 'hi', idempotency_key: key) }
      assert_error('invalid_request') { client.handoffs.ask(prompt: 'hi', options: %w[a b], idempotency_key: key) }
    end
    assert_equal 3, transport.requests.size
  end

  def test_ask_normalizes_bare_string_options
    client, transport = client(status: 201, body: { 'id' => 'h3', 'kind' => 'question' })
    client.handoffs.ask(prompt: 'Ship?', options: ['deploy', { value: 'hold', label: 'Hold', style: 'danger' }],
                        idempotency_key: 'ship-1')
    body = json_body(transport.last)
    assert_equal 'question', body['kind']
    assert_equal [{ 'value' => 'deploy', 'label' => 'deploy' }, { 'value' => 'hold', 'label' => 'Hold', 'style' => 'danger' }],
                 body['options']
  end

  def test_ask_needs_two_to_four_options_and_a_prompt
    client, transport = client(status: 201, body: { 'id' => 'h3' })
    [[], ['one'], %w[a b c d e], nil, 'ab'].each do |options|
      assert_error('invalid_request') { client.handoffs.ask(prompt: 'x', options: options) }
    end
    assert_error('invalid_request') { client.handoffs.ask(prompt: '', options: %w[a b]) }
    assert_error('invalid_data') { client.handoffs.ask(prompt: 'x', options: %w[a b], data: { actions: [{}] }) }
    assert_error('invalid_request') { client.handoffs.request_ack(prompt: '') }
    assert_empty transport.requests
  end

  def test_handoffs_get_list_and_idempotency_conflict
    client, transport = client(status: 200, body: { 'handoffs' => [{ 'id' => 'h1' }] })
    assert_equal [{ 'id' => 'h1' }], client.handoffs.list(state: 'all')
    assert_equal({ 'state' => 'all' }, query_of(transport.last))
    client.handoffs.list
    assert_equal({}, query_of(transport.last))
    client.handoffs.get('h1')
    assert_equal '/api/agent/handoffs/h1', path_of(transport.last)
    assert_error('invalid_request') { client.handoffs.get('') }

    client, = client(status: 409, body: { 'code' => 'idempotency_conflict', 'message' => 'different body' })
    assert_includes PingRoom::HANDOFF_ERROR_CODES, 'idempotency_conflict'
    assert_error('idempotency_conflict', status: 409) { client.handoffs.request_ack(prompt: 'x', idempotency_key: 'k') }
  end

  def test_a_negative_answer_is_a_successful_result
    answered = { 'id' => 'h-9', 'kind' => 'question', 'state' => 'answered', 'answer' => { 'value' => 'hold' }, 'expires_at' => nil }
    client = PingRoom::Client.new(token: TOKEN, clock: FakeClock.new, transport: FakeTransport.new(status: 200, body: answered))
    assert_equal 'hold', client.handoffs.wait_for_result('h-9')['answer']['value']
  end
end
