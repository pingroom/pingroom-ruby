# frozen_string_literal: true

# The official Ruby SDK for the PingRoom agent API.
#
#   require 'pingroom'
#   client = PingRoom::Client.new(token: ENV.fetch('PINGROOM_TOKEN'))
#   client.broadcast('ab12cd', message: 'Deploy shipped')
#
# Standard library only: net/http, json, openssl, uri, securerandom.
require_relative 'pingroom/version'
require_relative 'pingroom/unset'
require_relative 'pingroom/errors'
require_relative 'pingroom/secret'
require_relative 'pingroom/cancellation'
require_relative 'pingroom/clock'
require_relative 'pingroom/guards'
require_relative 'pingroom/url'
require_relative 'pingroom/transport'
require_relative 'pingroom/http_client'
require_relative 'pingroom/polling'
require_relative 'pingroom/ping_actions'
require_relative 'pingroom/ping_action'
require_relative 'pingroom/link_ping'
require_relative 'pingroom/location_ping'
require_relative 'pingroom/metric_rules'
require_relative 'pingroom/live_status'
require_relative 'pingroom/webhook'
require_relative 'pingroom/client'
