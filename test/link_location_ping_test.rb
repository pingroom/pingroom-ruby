# frozen_string_literal: true

require_relative 'test_helper'

# Expectations come from sdk/test/linkPing.test.mjs and locationPing.test.mjs.
class LinkLocationPingTest < Minitest::Test
  def test_link_ping_builds_the_data_fragment
    assert_equal({ 'url' => 'https://ci.example.com/b/512', 'button_label' => 'Open build' },
                 PingRoom.link_ping(url: 'https://ci.example.com/b/512', button_label: 'Open build'))
    assert_equal({ 'url' => 'https://example.com' }, PingRoom.link_ping(url: 'https://example.com'))
    assert_equal({ 'url' => 'http://example.com/a?b=c[1]|d', 'button_label' => '' },
                 PingRoom.link_ping(url: 'http://example.com/a?b=c[1]|d', button_label: ''))
  end

  def test_link_ping_rejects_what_it_should
    assert_raises(ArgumentError, 'not a valid URL') { PingRoom.link_ping(url: '/relative') }
    assert_match(/not a valid URL/, assert_raises(ArgumentError) { PingRoom.link_ping(url: '/relative') }.message)
    assert_match(/not a valid URL/, assert_raises(ArgumentError) { PingRoom.link_ping(url: 'not a url') }.message)
    assert_match(/not a valid URL/, assert_raises(ArgumentError) { PingRoom.link_ping(url: 'https://') }.message)
    ['https://example.com:bad/x', 'https://example.com:99999/', 'https://:8080/', 'https://[::1/'].each do |url|
      assert_match(/not a valid URL/, assert_raises(ArgumentError, url) { PingRoom.link_ping(url: url) }.message)
    end
    ['https://example.com:8443/x', 'https://example.com:/x', 'https://user:pw@example.com:80/', 'http://[::1]:3000/'].each do |url|
      assert_equal({ 'url' => url }, PingRoom.link_ping(url: url))
    end
    assert_match(/not a valid URL/, assert_raises(ArgumentError) { PingRoom.link_ping(url: nil) }.message)
    assert_match(/absolute http\(s\)/, assert_raises(ArgumentError) { PingRoom.link_ping(url: 'ftp://example.com/x') }.message)
    assert_match(/absolute http\(s\)/, assert_raises(ArgumentError) { PingRoom.link_ping(url: 'javascript:alert(1)') }.message)
    assert_match(/at most 2048/, assert_raises(ArgumentError) { PingRoom.link_ping(url: "https://example.com/#{'x' * 2048}") }.message)
    assert_match(/at most 26/, assert_raises(ArgumentError) { PingRoom.link_ping(url: 'https://example.com', button_label: 'x' * 27) }.message)
    assert_raises(ArgumentError) { PingRoom.link_ping(url: 'https://example.com', button_label: nil) }
  end

  def test_link_ping_counts_characters_like_the_server
    label = '😀' * 14
    assert_equal({ 'url' => 'https://example.com', 'button_label' => label },
                 PingRoom.link_ping(url: 'https://example.com', button_label: label))
    assert_raises(ArgumentError) { PingRoom.link_ping(url: 'https://example.com', button_label: '😀' * 27) }
    url = "https://example.com/#{'é' * 2028}"
    assert_equal 2048, url.length
    assert_equal url, PingRoom.link_ping(url: url)['url']
  end

  def test_location_ping_builds_the_reserved_fragment
    assert_equal(
      { 'location' => { 'latitude' => 25.2048, 'longitude' => 55.2708, 'label' => 'Dubai Mall', 'address' => 'Downtown Dubai' } },
      PingRoom.location_ping(latitude: 25.2048, longitude: 55.2708, label: 'Dubai Mall', address: 'Downtown Dubai')
    )
    assert_equal({ 'location' => { 'latitude' => -90, 'longitude' => 180 } }, PingRoom.location_ping(latitude: -90, longitude: 180))
    assert_equal({ 'location' => { 'latitude' => 90, 'longitude' => -180 } }, PingRoom.location_ping(latitude: 90, longitude: -180))
  end

  def test_location_ping_requires_finite_numbers_in_range
    ['25.2', Float::NAN, Float::INFINITY, -Float::INFINITY, nil, true].each do |latitude|
      error = assert_raises(ArgumentError) { PingRoom.location_ping(latitude: latitude, longitude: 55.3) }
      assert_match(/latitude must be a finite JSON number/, error.message)
    end
    assert_match(/longitude must be a finite JSON number/,
                 assert_raises(ArgumentError) { PingRoom.location_ping(latitude: 25.2, longitude: '55.3') }.message)
    assert_match(/latitude.*-90.*90/, assert_raises(ArgumentError) { PingRoom.location_ping(latitude: 90.000001, longitude: 0) }.message)
    assert_match(/longitude.*-180.*180/, assert_raises(ArgumentError) { PingRoom.location_ping(latitude: 0, longitude: -180.000001) }.message)
  end

  def test_location_ping_caps_label_and_address_in_characters
    assert PingRoom.location_ping(latitude: 0, longitude: 0, label: '📍' * 100, address: '📍' * 255)
    assert_match(/label must be at most 100 characters/,
                 assert_raises(ArgumentError) { PingRoom.location_ping(latitude: 0, longitude: 0, label: '📍' * 101) }.message)
    assert_match(/address must be at most 255 characters/,
                 assert_raises(ArgumentError) { PingRoom.location_ping(latitude: 0, longitude: 0, address: '📍' * 256) }.message)
    assert_match(/label must be a string/, assert_raises(ArgumentError) { PingRoom.location_ping(latitude: 0, longitude: 0, label: nil) }.message)
    assert_match(/address must be a string/, assert_raises(ArgumentError) { PingRoom.location_ping(latitude: 0, longitude: 0, address: 123) }.message)
  end

  def test_extract_location_ping_returns_a_validated_copy_or_nil
    source = { 'location' => { 'latitude' => 51.5072, 'longitude' => -0.1276, 'label' => 'London' }, 'sibling' => true }
    assert_equal({ 'latitude' => 51.5072, 'longitude' => -0.1276, 'label' => 'London' }, PingRoom.extract_location_ping(source))
    refute_same source['location'], PingRoom.extract_location_ping(source)
    assert_equal({ 'latitude' => 1, 'longitude' => 2 }, PingRoom.extract_location_ping(location: { latitude: 1, longitude: 2 }))
    assert_nil PingRoom.extract_location_ping({})
    assert_nil PingRoom.extract_location_ping('location' => { 'latitude' => '51.5', 'longitude' => -0.1 })
    assert_nil PingRoom.extract_location_ping('location' => 'x')
    assert_nil PingRoom.extract_location_ping(nil)
    assert_nil PingRoom.extract_location_ping([1])
  end
end
