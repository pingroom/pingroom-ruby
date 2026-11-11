# frozen_string_literal: true

require_relative 'base'
require_relative '../metric_rules'

module PingRoom
  # `client.metrics`: room metrics, named values a script keeps in a room for a
  # phone widget to show. Setting one sends no Ping and no push.
  class Metrics < Namespace
    # The room's metrics, oldest first, with the per-room limit:
    # `{ 'metrics' => [...], 'limit' => 8 }`. Needs the `pingroom:metrics:read`
    # scope; the agent's human only has to be a member.
    def list(invite_code)
      @http.request('GET', "/api/agent/rooms/#{Guards.enc(invite_code)}/metrics")
    end

    # Set a metric's value, creating the metric when the key is new (a PUT, an
    # upsert). Needs the `pingroom:metrics:write` scope and a human who owns or
    # administers the room. A new metric's label defaults to its key and its
    # format to `number` or `text` by the value's type; a room holds at most 8
    # (`metrics_limit_reached`).
    #
    # Writing the value the metric already has changes nothing and keeps
    # `value_updated_at`, so a script may repeat itself freely. The key is
    # trimmed and lowercased; the value is raw, never pre-formatted (12400, not
    # "$12,400").
    #
    #   value:  a finite Numeric (absolute value at most 1e15), or for `text` a
    #           String of at most 24 characters
    #   label:  at most 24 characters
    #   format: 'number', 'currency', 'percent', 'unit' or 'text'
    #   unit:   an ISO 4217 code for `currency`, 1-8 characters for `unit`
    def set(invite_code, key, value:, label: UNSET, format: UNSET, unit: UNSET)
      normalized_key = MetricRules.normalize_key(key)
      fields = Guards.drop_unset('value' => value, 'label' => label, 'format' => format, 'unit' => unit)
      MetricRules.assert_fields(fields, require_value: true)
      @http.request('PUT', "/api/agent/rooms/#{Guards.enc(invite_code)}/metrics/#{Guards.enc(normalized_key)}",
                    json: fields)
    end

    # Delete a metric. Raises Error `metric_not_found` when the room has no such
    # key. Returns nil.
    def delete(invite_code, key)
      normalized_key = MetricRules.normalize_key(key)
      @http.request('DELETE', "/api/agent/rooms/#{Guards.enc(invite_code)}/metrics/#{Guards.enc(normalized_key)}")
      nil
    end
  end
end
