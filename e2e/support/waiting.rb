module E2E
  # A scenario found something wrong
  class Failure < StandardError; end

  # Long enough for a slow, busy machine. Nothing waits this long unless
  # something is wrong.
  LIMIT = 60

  def self.now
    Process.clock_gettime(Process::CLOCK_MONOTONIC)
  end

  # Returns the block's first true value
  def self.wait_until(description, limit: LIMIT)
    deadline = now + limit
    until (result = yield)
      raise Failure, "Waited #{limit} seconds in vain until #{description}" if now > deadline
      sleep 0.02
    end
    result
  end
end
