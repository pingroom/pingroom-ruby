# frozen_string_literal: true

require_relative 'guards'
require_relative 'unset'

module PingRoom
  # Live-status streams: the wire contract for driving a Live Activity.
  #
  # A stream is keyed by `correlation_id`: the first Ping starts a live card on
  # every room member's lock screen (one alert), further `running` Pings move
  # it silently, and the first `done` or `failed` sends one completion alert
  # and ends it. See https://pingroom.io/liveactivities.md.
  #
  # Each builder returns the full body as a Hash with String keys, ready for
  # Live#push or Webhook.send_incoming:
  #
  #   client.live.push('AB12CD', PingRoom::LiveStatus.progress('deploy-42', state: 'running',
  #                                                                          message: 'Building image', progress: 0.4))
  #
  # `live` is the `live_status` object (only `state` is required; every other
  # field is read by the template you selected). `rest` holds what rides beside
  # it: `title`, `action`, `data`, `tags`, `requires_ack`, `ack_timeout_seconds`.
  # Pass `rest` as a second Hash: `progress('id', { state: 'running' }, { title: 'Build' })`.
  #
  # `template` and `steps` are fixed at stream creation. A `running` ping whose
  # `steps` differs from the stored list is rejected with 422 `steps_immutable`;
  # `segments` (progress) and `started_at` (timer) are fixed the same way, with
  # `segments_immutable` and `started_at_immutable`. Content set at creation is
  # sticky, so a sparse update carrying just `progress` keeps rendering the full
  # template, and a bare `{ state: 'done' }` ends on the finished card.
  module LiveStatus
    # Every `live_status.template` the server accepts, in the frozen wire order
    # (pinned to docs/contracts/live-templates.json by
    # test/contract_live_templates_test.rb). An app that does not know one shows
    # the `status` layout, so a template added later never leaves a card blank.
    TEMPLATES = %w[status steps progress metrics countdown question matchup claim timer value stats].freeze

    # The server's limits on the fields the `timer`, `value`, `stats` and
    # segmented `progress` layouts added. The SDK does not enforce them (the
    # server answers 422 with the rule it broke); they are here for a caller
    # that wants to check before sending. Lengths are in characters.
    LIMITS = {
      value_length: 24,
      value_label_length: 24,
      delta_length: 12,
      stats_min: 4,
      stats_max: 8,
      stat_label_length: 24,
      stat_value_length: 24,
      segments_min: 2,
      segments_max: 20
    }.freeze

    STATES = %w[running done failed].freeze

    module_function

    # Default template: a title line plus a status dot, with optional progress.
    def status(correlation_id, live = {}, rest = {})
      build(correlation_id, { 'template' => 'status' }, live, rest)
    end

    # A segmented step tracker. `steps` (2-8 labels) is required on the first Ping.
    def steps(correlation_id, live = {}, rest = {})
      build(correlation_id, { 'template' => 'steps' }, live, rest)
    end

    # A determinate progress bar with an optional live ETA. Set `segments`
    # (2-20) and `current_segment` to draw it in equal segments; `progress` is
    # then derived as `current_segment / segments` when you omit it.
    def progress(correlation_id, live = {}, rest = {})
      build(correlation_id, { 'template' => 'progress' }, live, rest)
    end

    # Up to 3 labelled counters.
    def metrics(correlation_id, live = {}, rest = {})
      build(correlation_id, { 'template' => 'metrics' }, live, rest)
    end

    # A large live timer counting down to `deadline_at` (epoch seconds).
    def countdown(correlation_id, live = {}, rest = {})
      build(correlation_id, { 'template' => 'countdown' }, live, rest)
    end

    # A prompt with up to 4 options shown on the lock screen.
    def question(correlation_id, live = {}, rest = {})
      build(correlation_id, { 'template' => 'question' }, live, rest)
    end

    # Two sides plus a center score or clock (`left`, `center`, `right`).
    def matchup(correlation_id, live = {}, rest = {})
      build(correlation_id, { 'template' => 'matchup' }, live, rest)
    end

    # "Who's on it?": a request one room member takes on. Private standard rooms
    # only. Pass the request text as `rest[:title]` (1 to 120 characters;
    # `live[:message]` is used when there is no title). Send `state: 'running'`
    # on the first Ping. `deadline_at` is optional, in the future and at most 8
    # hours away. After creation the request moves with Live#claim.
    def claim(correlation_id, live = {}, rest = {})
      build(correlation_id, { 'template' => 'claim' }, live, rest)
    end

    # A timer counting UP from `started_at`, kept by the device so it needs no
    # per-second pushes. `started_at` defaults to the first Ping's time. Send an
    # update at least every 15 minutes or the stream is ended as stale.
    def timer(correlation_id, live = {}, rest = {})
      build(correlation_id, { 'template' => 'timer' }, live, rest)
    end

    # One prominent `value` (required on the first Ping, at most 24
    # characters) with an optional `value_label`, `delta` and `trend`
    # ('up', 'down' or 'flat').
    def value(correlation_id, live = {}, rest = {})
      build(correlation_id, { 'template' => 'value' }, live, rest)
    end

    # Four to eight labelled values in `stats` (`{ label:, value: }` pairs),
    # required on the first Ping. Use `metrics` for up to 3.
    def stats(correlation_id, live = {}, rest = {})
      build(correlation_id, { 'template' => 'stats' }, live, rest)
    end

    # An urgent stream, delivered time-sensitive from the start so it breaks
    # through Focus. This is a `category`, not a `template`, and the only way
    # to start a STREAM time-sensitive. Fixed at creation.
    def alert(correlation_id, live = {}, rest = {})
      build(correlation_id, { 'category' => 'alert' }, live, rest)
    end

    # Finish a stream. The one alert your stream earns.
    def done(correlation_id, message = nil, rest = {})
      finish(correlation_id, 'done', message, rest)
    end

    # Finish a stream unsuccessfully.
    def failed(correlation_id, message = nil, rest = {})
      finish(correlation_id, 'failed', message, rest)
    end

    def build(correlation_id, stamp, live, rest)
      {
        'correlation_id' => correlation_id,
        'live_status' => stamp.merge(Guards.normalize_json(live || {}))
      }.merge(Guards.normalize_json(rest || {}))
    end

    def finish(correlation_id, state, message, rest)
      live = { 'state' => state }
      live['message'] = message if message && message != ''
      build(correlation_id, {}, live, rest)
    end
    private_class_method :build, :finish
  end
end
