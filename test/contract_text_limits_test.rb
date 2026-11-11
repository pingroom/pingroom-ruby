# frozen_string_literal: true

require_relative 'test_helper'

# Checks this SDK's copies of server text limits against
# test/contracts/text-limits.json (Laravel writes it from the real Form Requests:
# docs/contracts/text-limits.json in the PingRoom workspace).
class ContractTextLimitsTest < Minitest::Test
  FIXTURE = TestSupport.fixture('text-limits.json')
  REGENERATE = FIXTURE['regenerate']

  # Fixture field => what this SDK holds for it.
  ENFORCED = {
    'ping.message.private' => PingRoom::Guards::MAX_PRIVATE_PING_MESSAGE_LENGTH,
    'ping.message.public' => PingRoom::Guards::MAX_PUBLIC_PING_MESSAGE_LENGTH,
    'ping.title' => PingRoom::Guards::MAX_PING_TITLE_LENGTH
  }.freeze

  # Fixture fields this SDK has no copy of (rooms, personal rooms, presets and
  # pairing are out of scope for 0.1.0). A new fixture field must be listed
  # here or enforced above, or the test fails and names it.
  NOT_ENFORCED = %w[
    room.name room.description room.handle room.password.create room.password.update personal_room.name
    personal_room.handle personal_room.pause_message contact_share.note qr_image.size quick_ping.label preset.title
    preset.slot_label question.option_label agent.label
  ].freeze

  def test_every_fixture_field_is_enforced_or_listed_as_not_enforced
    assert_equal 'text-limits', FIXTURE['contract']
    assert_empty FIXTURE['fields'].keys - ENFORCED.keys - NOT_ENFORCED,
                 "docs/contracts/text-limits.json has fields this SDK has not classified. #{REGENERATE}"
    assert_empty (ENFORCED.keys + NOT_ENFORCED) - FIXTURE['fields'].keys, 'a field this test lists is gone from the fixture'
  end

  def test_the_limits_this_sdk_enforces_are_the_servers
    ENFORCED.each do |field, value|
      spec = FIXTURE['fields'].fetch(field)
      assert_equal 'code_points', spec['unit'], field
      assert_equal spec['max'], value, "#{field}: the SDK says #{value}, the server #{spec['max']}. #{REGENERATE}"
    end
  end

  def test_the_enforced_limits_are_counted_in_code_points_on_the_wire
    client, transport = client(status: 201, body: { 'id' => 'n1' })
    # 160 astral characters are 320 UTF-16 units: counted as the server does, they fit.
    client.broadcast('AB12', message: '😀' * 160, title: '😀' * 40)
    assert_equal 1, transport.requests.size
    assert_error('invalid_request') { client.broadcast('AB12', message: '😀' * 161) }
    assert_error('invalid_request') { client.broadcast('AB12', message: 'ok', title: '😀' * 41) }
    # A decomposed é is two code points: counted the way mb_strlen counts.
    assert_error('invalid_request') { client.broadcast('AB12', message: 'é' * 81) }
    client.broadcast('AB12', message: 'é' * 80)
  end

  def test_the_documented_private_room_limit_is_left_to_the_server
    client, transport = client(status: 201, body: { 'id' => 'n1' })
    client.broadcast('AB12', message: 'm' * (PingRoom::Guards::MAX_PRIVATE_PING_MESSAGE_LENGTH + 1))
    assert_equal 1, transport.requests.size, 'the invite code does not say whether the room is public'
  end
end
