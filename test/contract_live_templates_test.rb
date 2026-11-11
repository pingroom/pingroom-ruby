# frozen_string_literal: true

require_relative 'test_helper'

# Pins the SDK's live-status template list and limits to
# test/contracts/live-templates.json (Laravel writes it from
# App\Support\LiveStatusRules: docs/contracts/live-templates.json in the
# PingRoom workspace). A template the server learned that the SDK did not would
# have no builder.
class ContractLiveTemplatesTest < Minitest::Test
  FIXTURE = TestSupport.fixture('live-templates.json')
  REGENERATE = FIXTURE['regenerate']

  # A template with no builder of its own, sent through live.push with
  # `template` set by hand. Empty today: every template has a builder.
  BUILT_THROUGH_GENERIC_PUSH = [].freeze

  def test_templates_are_the_fixture_list_names_and_order
    assert_equal FIXTURE['templates'], PingRoom::LiveStatus::TEMPLATES,
                 "TEMPLATES disagrees with live-templates.json. The server's list is the truth. #{REGENERATE}"
  end

  def test_every_fixture_template_has_a_builder_that_stamps_it
    (FIXTURE['templates'] - BUILT_THROUGH_GENERIC_PUSH).each do |template|
      assert_respond_to PingRoom::LiveStatus, template, "PingRoom::LiveStatus.#{template} is missing"
      assert_equal template, PingRoom::LiveStatus.public_send(template, 'c', state: 'running')['live_status']['template']
    end
  end

  def test_the_template_an_unknown_one_folds_back_onto_is_listed
    assert_includes PingRoom::LiveStatus::TEMPLATES, FIXTURE['fallback_template']
  end

  def test_every_field_a_template_owns_survives_a_builder_round_trip_and_has_limits
    FIXTURE['template_fields'].each do |template, fields|
      fields.each do |field|
        assert FIXTURE['fields'][field], "the fixture owns #{template}.#{field} but gives it no limits"
        body = PingRoom::LiveStatus.public_send(template, 'c', { state: 'running', field => 'x' })
        assert_equal 'x', body['live_status'][field], "LiveStatus.#{template} dropped #{field}"
      end
    end
  end

  def test_the_limits_the_sdk_exports_are_the_fixture_limits
    fields = FIXTURE['fields']
    expected = {
      value_length: fields['value']['max'], value_label_length: fields['value_label']['max'],
      delta_length: fields['delta']['max'], stats_min: fields['stats']['min'], stats_max: fields['stats']['max'],
      stat_label_length: fields['stats']['item']['label']['max'], stat_value_length: fields['stats']['item']['value']['max'],
      segments_min: fields['segments']['min'], segments_max: fields['segments']['max']
    }
    assert_equal expected, PingRoom::LiveStatus::LIMITS, "LIMITS disagrees with live-templates.json. #{REGENERATE}"
  end

  def test_the_immutable_fields_are_the_ones_the_sdk_documents
    # steps (steps_immutable), segments (segments_immutable), started_at
    # (started_at_immutable): carried in the LiveStatus doc comments, so a new
    # immutable field means a doc change first.
    assert_equal({ 'steps' => ['steps'], 'progress' => ['segments'], 'timer' => ['started_at'] }, FIXTURE['immutable_fields'])
    source = File.read(File.expand_path('../lib/pingroom/live_status.rb', __dir__))
    %w[steps_immutable segments_immutable started_at_immutable].each { |code| assert_includes source, code }
  end

  def test_the_message_limit_is_documented_and_not_enforced_by_the_builders
    assert_equal 256, FIXTURE['message_max']
    ping = PingRoom::LiveStatus.status('c', state: 'running', message: 'x' * 300)
    assert_equal 300, ping['live_status']['message'].length
  end
end
