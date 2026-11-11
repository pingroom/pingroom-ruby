# Changelog

## 0.1.0 (2026-11-11)

First release. Behaviour follows the TypeScript SDK (`@pingroom/sdk` 0.9.0 and the unreleased changes in its changelog on this date); each request has the same method, path, query, JSON body keys and headers.

### Added

- `PingRoom::Client`: token, base URL (`PINGROOM_API_URL`, then `PINGROOM_BASE_URL`, then `https://api.pingroom.io`), per-request timeout, injectable transport and clock, user agent `pingroom-ruby/<version>`. https is required unless the host is loopback or `allow_insecure: true`. Any redirect is refused (`redirect_refused`); the token never appears in `inspect`, `to_s`, `pp`, `to_h` or an error message.
- `PingRoom::Error` with `status`, `code`, `message`, `retry_after` and `body`; `TimeoutError`, `NetworkError` and `CancelledError`; the error-code lists the TypeScript SDK exports.
- `Client#broadcast` with tags, `replace_key`, buttons, acknowledgement options, attachment ids and an idempotency key; `PingRoom.link_ping`, `PingRoom.location_ping`, `PingRoom.extract_location_ping`, and `PingRoom::PingAction.open_url` / `.webhook`.
- `client.notifications`: `list`, `get`, `wait`, `listen`, `wait_for_acknowledgement`, `replace`, `withdraw`.
- `client.questions` (ask, get, wait, wait_for_answer, list, cancel), `client.approvals` (request, get, wait, wait_for_decision) and `client.handoffs` (request_ack, ask, get, wait_for_result, list). The blocking waits poll at least 2.1 s apart, back off from 1 s to 30 s, honour `Retry-After`, stop with `unavailable` after the bounds the TypeScript SDK uses, and take `cancellation:` and `on_retry:`.
- `client.live` (push, get, claim) and `PingRoom::LiveStatus` builders for every template: status, steps, progress (with segments), metrics, countdown, question, matchup, claim, timer, value and stats, plus alert, done and failed.
- `client.metrics` (list, set, delete) and `client.attachments` (upload, content, manifest, delete).
- `PingRoom::Webhook.send_incoming` for a room's incoming-webhook URL, with every field the endpoint accepts (including `tags`, `replace_key`, `metric`, `live_status` and `data.actions`) and the same client-side checks.
- `PingRoom::Webhook.verify_signature` for V1 and V2 signatures, including Ping button deliveries: constant-time comparison, replay window, `require_v2:`, raw String body only.
- Client-side checks that match the TypeScript SDK: text lengths in code points, the 8 KB `data` cap measured as PHP's `json_encode` writes it, 25 keys, tags, replace keys, Idempotency-Key, buttons, metrics. Tests replay the server's contract fixtures (`test/contracts/`).

### Not included

Agent registration, pairing and OAuth helpers, rooms, webhooks and quick-action management, `actions.trigger`, the agent directory, profile, inbox, code redemption and the MCP client.
