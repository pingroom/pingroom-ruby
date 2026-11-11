# Contract fixtures

These four files are copies of the cross-repo contract fixtures in the PingRoom workspace's `docs/contracts/` folder. Laravel's tests write each one from the real server code and the SDKs read them, so a drift fails a test and names what changed. The tests here that read them are `contract_*_test.rb`.

- `structured-ping-vectors.json`: the server's verdict on `data` size and key count, Idempotency-Key and link `button_label`.
- `text-limits.json`: text and size limits per field.
- `ping-actions.json`: the limits, reserved labels, label and URL verdicts and the signing vector for buttons on a Ping.
- `live-templates.json`: the live card templates, their fields, immutable fields and limits.

Do not edit them by hand. To refresh them, regenerate the fixture in the workspace (the command is in the file's `regenerate` field, and in `docs/contracts/README.md`), then copy the four files here:

```sh
cp ../docs/contracts/{structured-ping-vectors,text-limits,ping-actions,live-templates}.json test/contracts/
bundle exec rake test
```

A failure after a refresh means the SDK has to change: the server's rule is the truth. Where this SDK and the server disagree on purpose (the Idempotency-Key is narrowed to printable ASCII because it travels as a header), the difference is pinned in `KNOWN_DRIFT` in the test, exactly, so fixing it forces the entry out.
