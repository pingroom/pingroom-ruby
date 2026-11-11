# frozen_string_literal: true

module PingRoom
  # Marks a keyword argument the caller did not pass. The API tells "absent"
  # from "null" in places (for example `data: nil` on a replace clears the
  # data, while leaving `data:` out keeps it), so `nil` is never used to mean
  # "not given". An argument that is UNSET is left out of the request; an
  # argument that is `nil` is sent as JSON null.
  UNSET = Object.new
  class << UNSET
    def inspect = 'PingRoom::UNSET'
    def to_s = 'PingRoom::UNSET'
  end
  UNSET.freeze
end
