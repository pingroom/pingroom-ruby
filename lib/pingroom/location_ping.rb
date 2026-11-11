# frozen_string_literal: true

require_relative 'guards'
require_relative 'unset'

module PingRoom
  LOCATION_PING_LABEL_MAX = 100
  LOCATION_PING_ADDRESS_MAX = 255

  # Location Pings: attach a map-ready point to a Ping. The wire shape is the
  # reserved `data.location` key:
  #
  #   client.broadcast('ab12cd', message: 'Meet me here',
  #                    data: { event: 'lunch' }.merge(
  #                      PingRoom.location_ping(latitude: 25.2048, longitude: 55.2708, label: 'Dubai Mall')
  #                    ))
  #
  # Raises ArgumentError on bad input. Returns { 'location' => { ... } }.
  def self.location_ping(latitude:, longitude:, label: UNSET, address: UNSET)
    { 'location' => validate_location(latitude: latitude, longitude: longitude, label: label, address: address) }
  end

  # Read a valid reserved location out of a received `data` Hash. Invalid or
  # absent location metadata is ignored (nil) instead of raising, so a
  # notification feed keeps processing.
  def self.extract_location_ping(data)
    return nil unless data.is_a?(Hash)

    data = data.transform_keys(&:to_s)
    return nil unless data.key?('location') && data['location'].is_a?(Hash)

    location = data['location'].transform_keys(&:to_s)
    validate_location(
      latitude: location['latitude'], longitude: location['longitude'],
      label: location.key?('label') ? location['label'] : UNSET,
      address: location.key?('address') ? location['address'] : UNSET
    )
  rescue ArgumentError
    nil
  end

  def self.location_coordinate(value, name, min, max)
    unless value.is_a?(Numeric) && !value.is_a?(Complex) && (value.is_a?(Integer) || value.to_f.finite?)
      raise ArgumentError, "location_ping: #{name} must be a finite JSON number"
    end
    raise ArgumentError, "location_ping: #{name} must be between #{min} and #{max}" if value < min || value > max

    value
  end

  def self.location_text(value, name, max)
    return UNSET if UNSET.equal?(value)
    raise ArgumentError, "location_ping: #{name} must be a string" unless value.is_a?(String)
    if Guards.as_utf8(value, name).length > max
      raise ArgumentError, "location_ping: #{name} must be at most #{max} characters"
    end

    value
  end

  def self.validate_location(latitude:, longitude:, label:, address:)
    location = {
      'latitude' => location_coordinate(latitude, 'latitude', -90, 90),
      'longitude' => location_coordinate(longitude, 'longitude', -180, 180)
    }
    label = location_text(label, 'label', LOCATION_PING_LABEL_MAX)
    address = location_text(address, 'address', LOCATION_PING_ADDRESS_MAX)
    location['label'] = label unless UNSET.equal?(label)
    location['address'] = address unless UNSET.equal?(address)
    location
  end
  private_class_method :location_coordinate, :location_text, :validate_location
end
