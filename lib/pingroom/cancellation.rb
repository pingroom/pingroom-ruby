# frozen_string_literal: true

module PingRoom
  # A flag one thread sets to stop a wait another thread is running. Pass it as
  # `cancellation:` to a wait or to Notifications#listen.
  #
  #   cancel = PingRoom::Cancellation.new
  #   Thread.new { sleep 60; cancel.cancel }
  #   client.questions.wait_for_answer(id, cancellation: cancel)
  #
  # A wait checks it between requests and sleeps on it, so it ends within one
  # poll: a request already in flight finishes (or times out) first. Waiting
  # raises the reason given to #cancel when that is an Exception, else a
  # PingRoom::CancelledError. Notifications#listen stops quietly instead.
  class Cancellation
    def initialize
      @mutex = Mutex.new
      @condition = ConditionVariable.new
      @cancelled = false
      @reason = nil
    end

    # Cancel. Later calls change nothing. `reason` may be an Exception to raise
    # from the wait.
    def cancel(reason = nil)
      @mutex.synchronize do
        return false if @cancelled

        @cancelled = true
        @reason = reason
        @condition.broadcast
      end
      true
    end

    def cancelled?
      @mutex.synchronize { @cancelled }
    end

    attr_reader :reason

    # Raise if cancelled.
    def raise_if_cancelled!
      return unless cancelled?

      raise(if @reason.is_a?(Exception)
              @reason
            else
              CancelledError.new(@reason ? @reason.to_s : 'Cancelled')
            end)
    end

    # Sleep up to `seconds`, waking early on cancel. True when cancelled.
    def wait(seconds)
      deadline = Process.clock_gettime(Process::CLOCK_MONOTONIC) + seconds
      @mutex.synchronize do
        until @cancelled
          remaining = deadline - Process.clock_gettime(Process::CLOCK_MONOTONIC)
          break if remaining <= 0

          @condition.wait(@mutex, remaining)
        end
        @cancelled
      end
    end
  end
end
