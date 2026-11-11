# frozen_string_literal: true

require_relative 'errors'
require_relative 'guards'
require_relative 'ping_actions'
require_relative 'unset'

module PingRoom
  # Buttons on a Ping: up to three, on the notification's long-press actions
  # and on the Ping's card in the app. They live under the reserved
  # `data.actions` key of Client#broadcast or an incoming webhook:
  #
  #   ping = client.broadcast(
  #     'ab12cd',
  #     message: 'Disk 91% on db-2',
  #     data: { actions: [
  #       PingRoom::PingAction.open_url('Open dashboard', 'https://grafana.example.com/d/disk'),
  #       PingRoom::PingAction.webhook('Clean up now', 'https://ops.example.com/cleanup',
  #                                    id: 'clean', style: 'danger', body: { host: 'db-2' })
  #     ] }
  #   )
  #   # Keep ping['action_signing_secret']: every tap on "Clean up now" reaches
  #   # https://ops.example.com/cleanup signed with it (PingRoom::Webhook.verify_signature).
  #
  # `open_url` opens an https page; the app shows its host under the label. A
  # `webhook` button never makes the phone call your URL: a tap calls PingRoom,
  # which POSTs a signed `notification.action` event to it (once per person,
  # for 24 hours). The room owner must be on Pro.
  #
  # Not in public or personal rooms, not with `requires_ack`, never on a
  # question, handoff, approval, live stream or replacement, and a Ping with
  # buttons cannot be replaced. Each builder checks its button the way the
  # server does and raises PingRoom::Error (code `invalid_data`) when the
  # server would refuse it. Each returns a Hash with String keys.
  module PingAction
    module_function

    # A button that opens an https link. The app shows the link's host under
    # the label.
    def open_url(label, url, id: UNSET, style: UNSET, body: UNSET)
      unless UNSET.equal?(body)
        raise Error.new('PingAction.open_url: only a webhook button takes a body.', code: 'invalid_data')
      end

      build(with_options({ 'label' => label, 'type' => 'open_url', 'url' => url }, id, style, UNSET))
    end

    # A button whose tap PingRoom delivers to your https URL as a signed
    # `notification.action` event. The URL takes no port. `body` is a JSON
    # object (at most 10 keys, 1024 bytes) echoed back as `body` on every tap.
    def webhook(label, url, id: UNSET, style: UNSET, body: UNSET)
      build(with_options({ 'label' => label, 'type' => 'webhook', 'url' => url }, id, style, body))
    end

    def with_options(base, id, style, body)
      out = base.dup
      out['id'] = id unless UNSET.equal?(id)
      out['style'] = style unless UNSET.equal?(style)
      out['body'] = body unless UNSET.equal?(body)
      Guards.normalize_json(out)
    end

    def build(input)
      actions, errors = PingActions.normalize([input])
      if !errors.empty? || actions.length != 1
        problems = errors.map do |field, message|
          name = field.sub(/\Adata\.actions\.0\.?/, '')
          "#{name.empty? ? 'button' : name}: #{message}"
        end
        raise Error.new("PingAction: #{problems.join(' ')}", code: 'invalid_data')
      end

      # The cleaned label is what every recipient sees.
      input.merge('label' => actions.first['label'])
    end
  end
end
