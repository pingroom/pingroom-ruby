# frozen_string_literal: true

require_relative 'guards'
require_relative 'unset'

module PingRoom
  LINK_PING_URL_MAX = 2048
  LINK_PING_LABEL_MAX = 26

  # Link Pings: make a Ping a tappable button that opens a URL.
  #
  # The server convention is two reserved keys inside the structured `data`
  # object: `url` (absolute http(s), at most 2048 characters) and
  # `button_label` (at most 26). This builds that fragment with the same checks,
  # so a bad link fails here instead of at the API:
  #
  #   client.broadcast('ab12cd', message: 'Build 512 ready',
  #                    data: { commit: 'abc123' }.merge(PingRoom.link_ping(url: 'https://ci.example.com/b/512',
  #                                                                         button_label: 'Open build')))
  #
  # Raises ArgumentError on bad input (a Hash with String keys comes back).
  def self.link_ping(url:, button_label: UNSET)
    raise ArgumentError, 'link_ping: url is not a valid URL' unless url.is_a?(String)

    url = Guards.as_utf8(url, 'url')
    match = %r{\A[\u0000- ]*([A-Za-z][A-Za-z0-9+.-]*):[/\\]*([^/\\?#]*)}.match(url)
    raise ArgumentError, 'link_ping: url is not a valid URL' unless match

    raise ArgumentError, 'link_ping: url must be an absolute http(s) URL' unless %w[http https].include?(match[1].downcase)

    host = match[2].sub(/\A.*@/, '')
    raise ArgumentError, 'link_ping: url is not a valid URL' unless host_and_port?(host)

    raise ArgumentError, "link_ping: url must be at most #{LINK_PING_URL_MAX} characters" if url.length > LINK_PING_URL_MAX

    if !UNSET.equal?(button_label) && !short_label?(button_label)
      raise ArgumentError, "link_ping: button_label must be at most #{LINK_PING_LABEL_MAX} characters"
    end

    out = { 'url' => url }
    out['button_label'] = button_label unless UNSET.equal?(button_label)
    out
  end

  # A host, and after it nothing or a numeric port a URL can carry. The
  # TypeScript SDK's URL parser and the server both refuse "https://h:abc/" and
  # "https://h:99999/", so they fail here instead of at the API.
  def self.host_and_port?(authority)
    match = /\A(\[[^\]]*\]|[^:\[\]]+)(?::(\d{0,5}))?\z/.match(authority)
    !match.nil? && (match[2].nil? || match[2].to_i <= 65_535)
  end
  private_class_method :host_and_port?

  def self.short_label?(label)
    label.is_a?(String) && Guards.as_utf8(label, 'button_label').length <= LINK_PING_LABEL_MAX
  end
  private_class_method :short_label?
end
