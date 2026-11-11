# frozen_string_literal: true

require_relative 'cancellation'

module PingRoom
  # Wall time and sleeping, behind one object so a test can replace both. A
  # clock answers `now_ms` (epoch milliseconds) and `sleep(seconds,
  # cancellation = nil)`. Pass one to Client.new as `clock:`.
  class SystemClock
    def now_ms
      (Time.now.to_f * 1000).floor
    end

    # Sleep `seconds`; return early when `cancellation` is cancelled.
    def sleep(seconds, cancellation = nil)
      if seconds <= 0
        Thread.pass
      elsif cancellation
        cancellation.wait(seconds)
      else
        Kernel.sleep(seconds)
      end
      nil
    end
  end
end
