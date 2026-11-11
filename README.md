# pingroom-ruby

The official Ruby SDK for the [PingRoom](https://pingroom.io) agent API. It sends Pings to a room, asks a human to approve or answer something and waits for the reply, listens for Pings coming back, drives live status cards, keeps room metrics, uploads attachments, and verifies the signatures PingRoom puts on its webhooks.

- Ruby 3.1 or newer. Standard library only (`net/http`, `json`, `openssl`, `uri`, `securerandom`); no runtime gems.
- Results are plain Hashes with String keys, exactly as the server sent them. Fields the SDK does not know about are kept.
- Requests match the [TypeScript SDK](https://github.com/pingroom/sdk) (`@pingroom/sdk`) method, path, query, JSON body and header for header.

## Install

```ruby
# Gemfile
gem 'pingroom'
```

or `gem install pingroom`.

## Quick start

```ruby
require 'pingroom'

client = PingRoom::Client.new(token: ENV.fetch('PINGROOM_TOKEN'))

# Send a Ping to a room you own.
client.broadcast('ab12cd', message: 'Deploy shipped', data: { version: '1.4.0' })

# Ask your human and wait for the tap.
approval = client.approvals.request('ab12cd', question: 'Ship 1.4.0 to production?', options: ['Ship it', 'Hold'])
decided = client.approvals.wait_for_decision(approval['id'])
puts 'go' if decided['status'] == 'decided' && decided['decision'] == 'Ship it'
```

`PingRoom.new(...)` is the same as `PingRoom::Client.new(...)`. The token is an agent credential (a Bearer token). Keep it on the server side.

## Sending

```ruby
ping = client.broadcast(
  'ab12cd',
  message: 'Build 512 failed',        # required; 120 characters in a private room, 160 in a public one
  title: 'CI',                        # at most 40 characters
  data: { branch: 'main' },           # a Hash: at most 25 keys, 8 KB as PHP's json_encode measures it
  tags: %w[ci prod],                  # up to 10 labels, each 1-32 characters of a-z 0-9 - _
  correlation_id: 'build-512',
  reply_to: 'build-511',
  requires_ack: true,                 # holds the Ping open until someone taps Acknowledge
  ack_mode: 'any',                    # or 'all'
  ack_timeout_seconds: 300,
  is_urgent: true,                    # delivery priority; independent of requires_ack
  attachment_ids: [file['id']],       # up to 4, from client.attachments.upload
  idempotency_key: 'build-512-failed'
)
```

`broadcast` also takes `action_number:` (a Quick Ping slot, 1-16), `action_icon:` and `replace_key:`.

**Absent and null are different.** A keyword you leave out is not sent. A keyword you set to `nil` is sent as JSON `null`. This matters for `notifications.replace` (below), where `title: nil` clears the title and leaving `title:` out keeps it. To pass an optional value through, use `PingRoom::UNSET` as its default (`title: PingRoom::UNSET`).

**Idempotency.** A send that times out may still have been delivered. Pass an `idempotency_key:` and use the same key when you retry: the server replays the first result instead of delivering again, so retrying with the same key is safe. The SDK sends it as the `Idempotency-Key` header, never in the body. A key is 1-255 printable ASCII characters (spaces allowed, ends trimmed as the server does). Anything else, such as an emoji, is refused before sending with `invalid_request`, because it cannot travel as a header. The SDK never retries a request on its own.

**Replace a Ping you keep updating.** Pass `replace_key:` (1-64 characters of letters, digits and `. _ : -`). While your earlier Ping with that key can still be replaced, the send replaces it in place and answers with that Ping and `replaced: true`; otherwise it sends a new Ping that keeps the key.

**Buttons.** Up to three buttons ride under the reserved `data.actions` key. The builders check each button the way the server does:

```ruby
ping = client.broadcast(
  'ab12cd',
  message: 'Disk 91% on db-2',
  data: { actions: [
    PingRoom::PingAction.open_url('Open dashboard', 'https://grafana.example.com/d/disk'),
    PingRoom::PingAction.webhook('Clean up now', 'https://ops.example.com/cleanup',
                                 id: 'clean', style: 'danger', body: { host: 'db-2' })
  ] }
)
ping['action_signing_secret'] # keep it: every tap on "Clean up now" is signed with it
```

**Link and location Pings.** These build the reserved `data` keys:

```ruby
data = { commit: 'abc123' }.merge(PingRoom.link_ping(url: 'https://ci.example.com/b/512', button_label: 'Open build'))
client.broadcast('ab12cd', message: 'Build 512 ready', data: data)

client.broadcast('ab12cd', message: 'Meet me here',
                 data: PingRoom.location_ping(latitude: 25.2048, longitude: 55.2708, label: 'Dubai Mall'))
```

## Reading, replacing and withdrawing Pings

```ruby
page = client.notifications.list(type: 'sent', tag: 'ci', limit: 10, page: 1)
page['data'].each { |row| puts row['message'] }

client.notifications.get(ping['id'])

# One long poll (up to 30 s). Pass the cursor from the last call.
result = client.notifications.wait(after: cursor, timeout: 20)

# A loop that long-polls, advances the cursor and yields each new Ping.
cancel = PingRoom::Cancellation.new
client.notifications.listen(cancellation: cancel) do |notification|
  puts notification['message']
  cancel.cancel if notification['message'] == 'stop'
end

# Wait for an acknowledgement (one bounded poll: state may still be "open").
client.notifications.wait_for_acknowledgement(ping['id'], timeout: 30)

# Change a Ping you sent, in place and silently. nil clears; leaving a keyword out keeps it.
client.notifications.replace('ab12cd', ping['id'], message: 'Build 512: green', title: nil)

# Take it back from every phone.
client.notifications.withdraw('ab12cd', ping['id'])
```

`listen` reads the current head first, so only Pings that land after the call are delivered. It leaves out everything sent as the connected account. Without a block it returns an Enumerator. It retries network errors, request timeouts, 429 and 5xx with a backoff and stops by raising on any other error.

## Questions, approvals and handoffs

```ruby
q = client.questions.ask('ab12cd', prompt: 'Which environment?',
                                   options: [{ value: 'prod', label: 'Production', style: 'primary' }, 'staging'],
                                   responder_scope: 'room', ttl: 600, idempotency_key: 'env-1')
answered = client.questions.wait_for_answer(q['id'])
puts answered['answer']['value'] if answered['state'] == 'answered'

poll = client.questions.ask('ab12cd', prompt: 'Which name?', options: %w[otter heron], resolution_policy: 'all')

task = client.handoffs.request_ack(prompt: 'Deploy is queued. Ack to proceed.', idempotency_key: 'deploy-1')
client.handoffs.wait_for_result(task['id'])

pick = client.handoffs.ask(prompt: 'Ship or hold?', options: %w[deploy hold])
client.handoffs.wait_for_result(pick['id'])
```

Also: `questions.get`, `questions.list(state:)`, `questions.cancel`, `approvals.get`, `handoffs.get`, `handoffs.list(state:)`, and one-poll versions `questions.wait`, `approvals.wait`.

The blocking waits (`questions.wait_for_answer`, `approvals.wait_for_decision`, `handoffs.wait_for_result`) behave like the TypeScript SDK's:

- Polls start at least 2.1 seconds apart, so one loop stays under the server's 30-requests-a-minute limit on each wait route.
- A response that is not the object you asked about, in a known state, raises `invalid_response` instead of being returned as an outcome.
- Network errors, request timeouts, 429 and 5xx are retried. The delay doubles from 1 s up to 30 s, and a server `Retry-After` (header or body) replaces it.
- Retries stop with code `unavailable` (the last failure is `error.cause`) once only failures have come back since the last valid response and the last-seen `expires_at` is more than 5 minutes past, or after 15 minutes of unbroken failures if no `expires_at` has been read.
- `on_retry: ->(error, attempt) { ... }` sees each retry. Raising from it ends the wait with that error.
- `cancellation:` stops a wait between requests. It raises the reason given to `cancel(reason)` when that is an Exception, else `PingRoom::CancelledError`. A request already in flight finishes first (at most its hold plus 10 s).

## Live status

A live-status stream is a card that updates itself on the members' lock screens. The builders return the whole body:

```ruby
live = PingRoom::LiveStatus
client.live.push('AB12CD', live.progress('deploy-42', state: 'running', message: 'Building', progress: 0.4))
client.live.push('AB12CD', live.steps('release-7', { state: 'running', steps: %w[Build Test Ship], current_step: 1 },
                                      { title: 'Release 7' }))
client.live.push('AB12CD', live.done('deploy-42', 'Shipped v1.4.0'))

snapshot = client.live.get('AB12CD', 'deploy-42') # nil only for a 404 "stream_not_found"
```

There is one builder per template: `status steps progress metrics countdown question matchup claim timer value stats`, plus `alert`, `done` and `failed`. The second argument is the `live_status` object; the optional third is what rides beside it (`title`, `action`, `data`, `tags`, ...). "Who's on it?" requests move with `client.live.claim(invite_code, notification_id, 'claim')` (`'release'`, `'done'` or `'cancel'` too). The builders do not enforce the server's field limits; the server answers 422 with the rule.

## Room metrics

```ruby
client.metrics.set('ab12cd', 'mrr', value: 12_400, label: 'MRR', format: 'currency', unit: 'USD')
client.metrics.list('ab12cd')   # => { 'metrics' => [...], 'limit' => 8 }
client.metrics.delete('ab12cd', 'mrr')
```

## Attachments

```ruby
file = client.attachments.upload(content: File.binread('report.pdf'), filename: 'report.pdf')
client.broadcast('ab12cd', message: 'Nightly report', attachment_ids: [file['id']])

client.attachments.content(file['id']).body   # raw bytes
client.attachments.manifest(file['id'])       # a zip's listing, else nil
client.attachments.delete(file['id'])
```

Files are 1 byte to 5 MiB; larger ones are refused before any bytes are sent (`attachment_too_large`). Uploading needs a Pro account.

## Incoming webhooks

A room's incoming-webhook URL carries its own secret, so no token is needed:

```ruby
PingRoom::Webhook.send_incoming(ENV.fetch('PINGROOM_WEBHOOK_URL'),
                                { message: 'Build #42 passed', data: { commit: 'abc123' }, tags: %w[ci] },
                                idempotency_key: 'build-42')
```

The payload is a Hash of wire fields: `title message action emoji icon color sound data correlation_id reply_to tags is_urgent requires_ack ack_mode ack_timeout_seconds live_status metric replace_key`. A field not in that list raises instead of being dropped. `live_status` and `metric` go at the top level, not inside `data`; a LiveStatus builder's result is already the right body. A `metric` and a `live_status` cannot be sent together.

## Verifying webhooks

PingRoom signs the webhooks it sends you, and the delivery of a Ping button's `webhook` action, with the same scheme. `X-PingRoom-Signature-V2` signs `"v2\n#{timestamp}\n#{delivery_id}\n#{raw_body}"`; the older `X-PingRoom-Signature` signs `"#{timestamp}.#{raw_body}"`. Both are lower-case hex HMAC-SHA256. Verify over the **raw** request body, not a re-serialized one.

```ruby
# config.ru (Rack). Rack is not a dependency of this gem.
require 'pingroom'

SECRET = ENV.fetch('PINGROOM_SIGNING_SECRET') # the webhook's signing secret, or a Ping's action_signing_secret

run lambda { |env|
  body = env['rack.input'].read             # the raw bytes
  env['rack.input'].rewind

  ok = PingRoom::Webhook.verify_signature(
    payload: body,
    signature_v2: env['HTTP_X_PINGROOM_SIGNATURE_V2'],
    signature: env['HTTP_X_PINGROOM_SIGNATURE'],
    timestamp: env['HTTP_X_PINGROOM_TIMESTAMP'],
    delivery_id: env['HTTP_X_PINGROOM_DELIVERY'],
    secret: SECRET,
    require_v2: true
  )
  next [401, { 'content-type' => 'text/plain' }, ['bad signature']] unless ok

  event = JSON.parse(body)
  # Delivered at least once: run each X-PingRoom-Delivery only once.
  [204, {}, []]
}
```

In Rails read `request.raw_post`; in Sinatra `request.body.read`.

- It returns `true` or `false` and never raises on a mismatch. It compares in constant time.
- Set `require_v2: true`. Every current delivery carries v2, and v1 does not sign `X-PingRoom-Delivery`: a captured body replayed under a new delivery id still passes v1. Without `require_v2` the method falls back to v1 only when no v2 signature is present.
- If a v2 signature is present it must verify; v1 is not tried as a fallback.
- A timestamp more than `max_age_seconds` (default 300) from now is refused.
- `payload:` must be a String. Anything else (a parsed Hash, `nil`, an IO) raises `TypeError`: a body parser that swallowed the raw bytes is a bug in the receiver, not a forged request.

## Errors

Every failure the SDK raises on purpose is a `PingRoom::Error` (a `StandardError`):

| Attribute | Meaning |
| --- | --- |
| `status` | The HTTP status, or `0` for a client-side or network failure. |
| `code` | The server's machine code (`code`, else `error`), or a client code. |
| `message` | The server's message, else the code, else `HTTP <status>`. |
| `retry_after` | Seconds to wait, from the body's `retry_after` or a numeric `Retry-After` header. |
| `body` | The parsed response body (or the raw text of a non-JSON one). |

Subclasses: `PingRoom::TimeoutError` (`timeout`), `PingRoom::NetworkError` (`network_error`), `PingRoom::CancelledError` (`cancelled`). Client-side codes: `invalid_request`, `invalid_data`, `invalid_url`, `insecure_url`, `no_token`, `redirect_refused`, `invalid_response` (a 2xx that is not what the call expects), `unavailable`, `attachment_too_large`.

```ruby
attempts = 0
begin
  client.broadcast('ab12cd', message: 'hi', idempotency_key: 'hello-1')
rescue PingRoom::Error => e
  raise unless e.status == 429 && (attempts += 1) <= 3

  sleep(e.retry_after || 1)
  retry # the same idempotency key, so a send the server already took is not repeated
end
```

Retry on the status, not on one code: route throttles answer `rate_limited`, but a public room's limit and a quick action's cooldown carry their own codes. The server's codes are exported by surface, as in the TypeScript SDK: `PingRoom::REPLACE_ERROR_CODES`, `WITHDRAW_ERROR_CODES`, `HANDOFF_ERROR_CODES`, `LIVE_CLAIM_ERROR_CODES`, `METRIC_ERROR_CODES`, `PING_ACTION_ERROR_CODES`, `QUICK_ACTION_ERROR_CODES`, `ROOM_SCOPED_ERROR_CODES`, `AGENT_INBOX_ERROR_CODES`, `COMMON_ERROR_CODES`, `REQUEST_LIMIT_ERROR_CODES`, and `AGENT_ERROR_CODES` for all of them. `link_ping`, `location_ping` and the `PingAction` builders raise `ArgumentError` or `PingRoom::Error` (`invalid_data`) for bad input.

The token never appears in `inspect`, `to_s`, `pp`, `to_h` or an error message. A redirect is never followed: any 3xx is refused with `redirect_refused`, so the token and request bodies are never forwarded to another origin. Plain `http://` base URLs are refused unless the host is loopback or you pass `allow_insecure: true`.

## Configuration

```ruby
PingRoom::Client.new(
  token: '...',                        # agent credential
  base_url: 'https://api.pingroom.io', # or PINGROOM_API_URL / PINGROOM_BASE_URL
  timeout: 30,                         # seconds per request; long polls use their hold + 10 s
  user_agent: 'my-bot/2',              # default: pingroom-ruby/<version>
  allow_insecure: false,
  transport: nil,                      # see below
  clock: nil                           # see below
)
```

`client.token = '...'` replaces the credential.

## Testing code that uses the SDK

Pass a transport: any object with `call(request)` that returns a `PingRoom::Transport::Response`. `request` has `http_method`, `url`, `headers`, `body` and `timeout`. Pass a clock (`now_ms` and `sleep(seconds, cancellation)`) so the wait loops do not really sleep.

```ruby
transport = lambda do |request|
  PingRoom::Transport::Response.new(200, {}, '{"id":"n1","message":"hi"}')
end
client = PingRoom::Client.new(token: 'test', transport: transport)
client.broadcast('ab12cd', message: 'hi')
```

This repository's own tests (`test/`) use a hand-written transport and never call the real API.

## Not yet

Version 0.1.0 does not include:

- Agent registration, pairing and OAuth helpers (`auth.*`), `connection` and `disconnect`.
- Rooms, incoming-webhook, quick-action and Quick Ping management, and `actions.trigger`.
- The agent directory, profile updates and the Agent Inbox activation helpers.
- Gift and promotional code redemption.
- The MCP JSON-RPC client.

## Compatibility

Covers the PingRoom agent API as of 2026-11-11: Pings with tags, replace keys, buttons, acknowledgement modes and attachments; link and location Pings; Ping history, long-poll waits, replace and withdraw; Questions and polls; approvals; handoffs; live status with every template (including timer, value, stats, segmented progress and "Who's on it?"); room metrics; attachments with zip manifests; incoming webhooks including `metric` and `live_status`; and V1 and V2 webhook signatures including Ping button deliveries. Behaviour follows `@pingroom/sdk` 0.9.0 and the unreleased changes listed in its changelog on that date.

## Development

```sh
bundle config set --local path vendor/bundle
bundle install
bundle exec rake test       # Minitest, no network
bundle exec rubocop
```

`test/contracts/` holds copies of four fixtures the PingRoom server tests write; see `test/contracts/README.md` for where they come from and how to refresh them.

## License

MIT
