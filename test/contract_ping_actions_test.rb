# frozen_string_literal: true

require_relative 'test_helper'
require 'openssl'

# Runs the SDK's button rules against test/contracts/ping-actions.json.
#
# Laravel writes that file from App\Support\PingActionRules
# (docs/contracts/ping-actions.json in the PingRoom workspace): the limits, the
# reserved labels, the verdict the real rules gave every label and URL vector,
# and the signing vector.
class ContractPingActionsTest < Minitest::Test
  FIXTURE = TestSupport.fixture('ping-actions.json')
  REGENERATE = 'Regenerate the fixture only from Laravel: WRITE_PING_ACTIONS_CONTRACT=1 php artisan test --compact tests/Unit/PingActionsContractTest.php'
  RULES = PingRoom::PingActions

  # Where the SDK and the server disagree TODAY, asserted exactly. Empty.
  KNOWN_DRIFT = { labels: [], urls: [] }.freeze

  def test_the_sdk_limits_are_the_servers
    limits = FIXTURE['limits']
    pattern = RULES::PING_ACTION_ID_PATTERN.source.sub('\\A', '^').sub('\\z', '$')
    assert_equal(
      { 'max_actions' => RULES::MAX_PING_ACTIONS, 'id_pattern' => pattern, 'label_max' => RULES::MAX_PING_ACTION_LABEL_LENGTH,
        'url_max' => RULES::MAX_PING_ACTION_URL_LENGTH, 'body_max_bytes' => RULES::MAX_PING_ACTION_BODY_BYTES,
        'body_max_keys' => RULES::MAX_PING_ACTION_BODY_KEYS, 'run_window_hours' => RULES::PING_ACTION_RUN_WINDOW_HOURS,
        'types' => RULES::PING_ACTION_TYPES, 'styles' => RULES::PING_ACTION_STYLES },
      limits, "lib/pingroom/ping_actions.rb disagrees with ping-actions.json limits. #{REGENERATE}"
    )
  end

  def test_the_sdk_refuses_exactly_the_servers_reserved_labels
    assert_equal FIXTURE['reserved_labels'], RULES::RESERVED_LABELS, "RESERVED_LABELS drifted. #{REGENERATE}"
    FIXTURE['reserved_labels'].each do |label|
      assert_equal label, RULES.comparison_form(label), "#{label} is not in its comparison form"
    end
  end

  def test_every_label_vector_gets_the_servers_verdict_and_cleaned_text
    assert_operator FIXTURE['label_vectors'].size, :>, 10
    observed = FIXTURE['label_vectors'].filter_map do |vector|
      verdict = RULES.clean_label(vector['label'])
      accepted = verdict.error.nil?
      if accepted != vector['accepted']
        { label: vector['label'], check: 'accepted', client: accepted, server: vector['accepted'] }
      elsif accepted && verdict.label != vector['cleaned']
        { label: vector['label'], check: 'cleaned', client: verdict.label, server: vector['cleaned'] }
      elsif !accepted && verdict.error != vector['reason']
        { label: vector['label'], check: 'reason', client: verdict.error, server: vector['reason'] }
      end
    end
    assert_equal KNOWN_DRIFT[:labels], observed, "unexpected SDK/server disagreement on a label. #{REGENERATE}"
  end

  def test_every_url_vector_gets_the_servers_verdict_and_host
    assert_operator FIXTURE['url_vectors'].size, :>, 10
    observed = FIXTURE['url_vectors'].filter_map do |vector|
      verdict = RULES.url_verdict(vector['url'], vector['type'])
      accepted = verdict.error.nil?
      if accepted != vector['accepted']
        { url: vector['url'], type: vector['type'], check: 'accepted', client: accepted, server: vector['accepted'] }
      elsif accepted && verdict.host != vector['host']
        { url: vector['url'], type: vector['type'], check: 'host', client: verdict.host, server: vector['host'] }
      elsif !accepted && verdict.error != vector['reason']
        { url: vector['url'], type: vector['type'], check: 'reason', client: verdict.error, server: vector['reason'] }
      end
    end
    assert_equal KNOWN_DRIFT[:urls], observed, "unexpected SDK/server disagreement on a URL. #{REGENERATE}"
  end

  # The documented signing vector: the secret a Ping's webhook buttons are
  # signed with is HMAC-SHA256(notification id) under an HKDF-SHA256 key from the
  # server's JWT secret. A client never holds that secret, so the SDK has no
  # derivation of its own; this proves the vector is what the verification here
  # accepts, which is how a receiver uses `action_signing_secret`.
  def test_the_signing_vector_derives_the_secret_a_button_delivery_verifies_with
    signing = FIXTURE['signing']
    signing['vectors'].each do |vector|
      key = OpenSSL::KDF.hkdf(vector['jwt_secret'], salt: '', info: signing['info'], length: 32, hash: 'SHA256')
      assert_equal vector['key_hex'], key.unpack1('H*')
      secret = OpenSSL::HMAC.hexdigest('SHA256', key, vector['notification_id'])
      assert_equal vector['secret'], secret

      # A `notification.action` delivery, signed with that per-Ping secret.
      body = JSON.generate('event' => 'notification.action', 'notification_id' => vector['notification_id'],
                           'action_id' => 'clean', 'room' => { 'code' => 'AB12CD', 'name' => 'Ops' },
                           'actor' => { 'id' => 'a' * 32, 'display_name' => 'Sam' }, 'correlation_id' => nil,
                           'body' => { 'host' => 'db-2' }, 'timestamp' => '2026-11-11T10:00:00+00:00')
      stamp = '1794146700'
      delivery = '0198f3c2-0000-7000-8000-00000000d311'
      v2 = OpenSSL::HMAC.hexdigest('SHA256', secret, "v2\n#{stamp}\n#{delivery}\n#{body}")
      v1 = OpenSSL::HMAC.hexdigest('SHA256', secret, "#{stamp}.#{body}")
      common = { payload: body, secret: secret, timestamp: stamp, now: stamp.to_i + 5 }
      assert PingRoom::Webhook.verify_signature(**common, signature_v2: v2, signature: v1, delivery_id: delivery, require_v2: true)
      refute PingRoom::Webhook.verify_signature(**common, signature_v2: v2, delivery_id: 'other', require_v2: true)
      refute PingRoom::Webhook.verify_signature(**common, secret: 'x' * 64, signature_v2: v2, delivery_id: delivery)
      refute PingRoom::Webhook.verify_signature(**common, payload: "#{body} ", signature_v2: v2, delivery_id: delivery)
    end
  end
end
