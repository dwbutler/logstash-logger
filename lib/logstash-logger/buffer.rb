# Forked from https://github.com/jordansissel/ruby-stud/blob/master/lib/stud/buffer.rb

module LogStashLogger

  # @author {Alex Dean}[http://github.com/alexdean]
  #
  # Implements a generic framework for accepting events which are later flushed
  # in batches. Flushing occurs whenever +:max_items+ or +:max_interval+ (seconds)
  # has been reached.
  #
  # Including class must implement +flush+, which will be called with all
  # accumulated items either when the output buffer fills (+:max_items+) or
  # when a fixed amount of time (+:max_interval+) passes.
  #
  # == batch_receive and flush
  # General receive/flush can be implemented in one of two ways.
  #
  # === batch_receive(event) / flush(events)
  # +flush+ will receive an array of events which were passed to +buffer_receive+.
  #
  #   batch_receive('one')
  #   batch_receive('two')
  #
  # will cause a flush invocation like
  #
  #   flush(['one', 'two'])
  #
  # === batch_receive(event, group) / flush(events, group)
  # flush() will receive an array of events, plus a grouping key.
  #
  #   batch_receive('one',   :server => 'a')
  #   batch_receive('two',   :server => 'b')
  #   batch_receive('three', :server => 'a')
  #   batch_receive('four',  :server => 'b')
  #
  # will result in the following flush calls
  #
  #   flush(['one', 'three'], {:server => 'a'})
  #   flush(['two', 'four'],  {:server => 'b'})
  #
  # Grouping keys can be anything which are valid Hash keys. (They don't have to
  # be hashes themselves.) Strings or Fixnums work fine. Use anything which you'd
  # like to receive in your +flush+ method to help enable different handling for
  # various groups of events.
  #
  # == on_flush_error
  # Including class may implement +on_flush_error+, which will be called with an
  # Exception instance whenever buffer_flush encounters an error.
  #
  # * +buffer_flush+ will automatically re-try failed flushes, so +on_flush_error+
  #   should not try to implement retry behavior.
  # * Exceptions occurring within +on_flush_error+ are not handled by
  #   +buffer_flush+.
  #
  # == on_full_buffer_receive
  # Including class may implement +on_full_buffer_receive+, which will be called
  # whenever +buffer_receive+ is called while the buffer is full.
  #
  # +on_full_buffer_receive+ will receive a Hash like <code>{:pending => 30,
  # :outgoing => 20}</code> which describes the internal state of the module at
  # the moment.
  #
  # == final flush
  # Including class should call <code>buffer_flush(:final => true)</code>
  # during a teardown/shutdown routine (after the last call to buffer_receive)
  # to ensure that all accumulated messages are flushed.
  module Buffer
    # Buffers to flush when the process exits. Weak keys, so an unreachable
    # device can be garbage-collected. A closed device stays registered: it can
    # be used again, and may still hold records its final flush could not send.
    # An output with a connection to end properly is registered even if it opted
    # out of the flush.
    AT_EXIT_REGISTRY = ObjectSpace::WeakMap.new

    at_exit do
      AT_EXIT_REGISTRY.each do |buffer, _|
        begin
          buffer.buffer_finish_at_exit
        rescue StandardError
        end
      end
    end

    # A failed flush that took at least this many seconds starts a hold-off:
    # threads that log, or call plain flush, do not try again until
    # buffer_max_interval has passed. This covers every way a collector can fail
    # to answer, whatever error the output raises. A failure that returns sooner,
    # such as a dropped or refused connection, is retried at once: it costs the
    # caller little, and waiting would let the buffer fill up and drop records.
    SLOW_FAILURE = 0.25

    # Initialize the buffer.
    #
    # Call directly from your constructor if you wish to set some non-default
    # options. Otherwise buffer_initialize will be called automatically during the
    # first buffer_receive call.
    #
    # Options:
    # * :max_items, Max number of items to buffer before flushing. Default 50.
    # * :max_interval, Max number of seconds to wait between flushes. Default 5.
    # * :logger, A logger to write log messages to. No default. Optional.
    # * :autoflush, Whether to immediately flush all inbound messages. Default true.
    # * :drop_messages_on_flush_error, Whether to drop messages when there is a flush error. Default false.
    # * :drop_messages_on_full_buffer, Whether to drop messages when the buffer is full. Default false.
    #
    # @param [Hash] options
    def buffer_initialize(options={})
      if ! self.class.method_defined?(:flush)
        raise ArgumentError, "Any class including Stud::Buffer must define a flush() method."
      end

      @buffer_config = {
        :max_items => options[:max_items] || 50,
        :max_interval => options[:max_interval] || 5,
        :logger => options[:logger] || nil,
        :autoflush => options.fetch(:autoflush, true),
        :has_on_flush_error => self.class.method_defined?(:on_flush_error),
        :has_on_full_buffer_receive => self.class.method_defined?(:on_full_buffer_receive),
        :drop_messages_on_flush_error => options.fetch(:drop_messages_on_flush_error, false),
        :drop_messages_on_full_buffer => options.fetch(:drop_messages_on_full_buffer, false),
        :flush_at_exit => options.fetch(:flush_at_exit, false),
        :final_flush_timeout => options.fetch(:final_flush_timeout, nil)
      }

      @buffer_fork_mutex = Mutex.new
      AT_EXIT_REGISTRY[self] = true if @buffer_config[:flush_at_exit]

      # Created here, before other threads can use the buffer, so they never
      # race to create it
      @flush_timer_mutex = Mutex.new

      # Not in @buffer_state, which drop_messages_on_flush_error replaces after
      # each failure
      @hold_off_until = nil
      @failing = false

      reset_buffer
    end

    def reset_buffer
      reset_flush_timer_thread
      # The new state starts with no count, so report the old one first
      report_dropped_records if @buffer_state

      @buffer_state = {
        # items accepted from including class
        :pending_items => {},
        :pending_count => 0,

        # guard access to pending_items & pending_count
        :pending_mutex => pending_mutex,

        # items which are currently being flushed
        :outgoing_items => {},
        :outgoing_count => 0,

        # ensure only 1 flush is operating at once
        :flush_mutex =>    flush_mutex,

        # data for timed flushes
        :last_flush =>     Time.now,
        :last_flush_error => nil,
        :timer =>          flush_timer_thread,

        # records dropped because the buffer was full, reported once per episode
        :dropped_count =>  0,
        :full_reported =>  false
      }

      # events we've accumulated
      buffer_clear_pending
      # Set last, so another thread never sees the new pid with the old state
      @buffer_pid = Process.pid
    end

    # Determine if +:max_items+ has been reached.
    #
    # buffer_receive calls will block while <code>buffer_full? == true</code>.
    #
    # @return [bool] Is the buffer full?
    def buffer_full?
      @buffer_state[:pending_count] + @buffer_state[:outgoing_count] >= @buffer_config[:max_items]
    end

    # Save an event for later delivery
    #
    # Events are grouped by the (optional) group parameter you provide.
    # Groups of events, plus the group name, are later passed to +flush+.
    #
    # This call will block if +:max_items+ has been reached.
    #
    # @see Stud::Buffer The overview has more information on grouping and flushing.
    #
    # @param event An item to buffer for flushing later.
    # @param group Optional grouping key. All events with the same key will be
    #              passed to +flush+ together, along with the grouping key itself.
    def buffer_receive(event, group=nil)
      buffer_initialize if ! @buffer_state
      buffer_after_fork

      make_room if buffer_full?

      while buffer_full? do
        dropping = @buffer_config[:drop_messages_on_full_buffer]
        report_full_buffer(dropping)
        # Drop this record, not the ones already queued
        return if dropping
        sleep 0.1
        make_room
      end
      report_dropped_records

      @buffer_state[:pending_mutex].synchronize do
        @buffer_state[:pending_items][group] << event
        @buffer_state[:pending_count] += 1
      end
      # Restarts the timer that buffer_stop_timer stopped when the device was
      # closed
      flush_timer_thread unless @flush_timer_thread

      buffer_send_received
    end

    # For a caller with other outputs to choose from: saves the event like
    # buffer_receive, but returns false instead of waiting, dropping it or
    # reporting a full buffer. Never sends, so it takes no lock that is held
    # during a connect or a send; call buffer_send_offered after it.
    #
    # While the last flush failed, the flush timer tests the output with the
    # items that wait here, and new ones are refused. If none waits, because the
    # failed ones were dropped, one item is accepted for the next test.
    # <code>:while_failing => true</code> accepts items as long as there is room.
    #
    # @return [bool] Is the event saved?
    def buffer_offer(event, group=nil, while_failing: false)
      buffer_after_fork
      # Without a timer, for example after a close, nothing would end the
      # failure or empty a full buffer
      flush_timer_thread unless @flush_timer_thread&.alive?

      @buffer_state[:pending_mutex].synchronize do
        return false if buffer_refuses?(while_failing)
        @buffer_state[:pending_items][group] << event
        @buffer_state[:pending_count] += 1
      end
      true
    end

    # Does what buffer_receive does once it has saved an item.
    def buffer_send_offered
      report_dropped_records
      buffer_send_received
    end

    # Did the last flush fail? Cleared by a successful flush, a reset or a fork.
    def buffer_failing?
      @failing
    end

    # Does buffer_receive wait for room, instead of dropping the item?
    def buffer_waits_when_full?
      !@buffer_config[:drop_messages_on_full_buffer]
    end

    # One round of waiting for room in a full buffer. While the output is
    # failing, only the flush timer tries it: a connect that stalls here would
    # keep the caller from noticing that another output has room.
    def buffer_wait_for_room
      report_full_buffer
      sleep 0.1
      make_room unless @failing
    end

    # Put items back into the pending queue for the next flush, without
    # applying the full-buffer policy. Safe to call from inside a flush.
    def buffer_requeue(items, group=nil)
      return if items.empty?
      @buffer_state[:pending_mutex].synchronize do
        @buffer_state[:pending_items][group].concat(items)
        @buffer_state[:pending_count] += items.size
      end
      # Belongs to the running flush, not to whichever state is current: a
      # reset during the flush must not carry it into the next one
      @flush_requeued = true
      buffer_attempt_failed
    end

    # For an output that handles an error itself instead of raising it: the
    # running flush did not reach the collector. Call from inside a flush.
    def buffer_attempt_failed
      @attempt_failed = true
    end

    # Try to flush events.
    #
    # Returns immediately if flushing is not necessary/possible at the moment:
    # * :max_items have not been accumulated
    # * :max_interval seconds have not elapased since the last flush
    # * another flush is in progress
    # * a slow failure started a hold-off, see SLOW_FAILURE
    #
    # <code>buffer_flush(:force => true)</code> will cause a flush to occur even
    # if +:max_items+ or +:max_interval+ have not been reached. A forced flush
    # will still return immediately (without flushing) if another flush is
    # currently in progress. It ignores a hold-off, unless <code>:hold_off => true</code>
    # is given too, as it is when a log call flushes.
    #
    # <code>buffer_flush(:final => true)</code> is identical to <code>buffer_flush(:force => true)</code>,
    # except that if another flush is already in progress, <code>buffer_flush(:final => true)</code>
    # will block/wait for the other flush to finish before proceeding.
    #
    # A block given to a final flush runs after it, while no other flush can
    # start. It does not run if the final flush gave up waiting for a running one.
    #
    # @param [Hash] options Optional. May be <code>{:force => true}</code> or <code>{:final => true}</code>.
    # @return [Fixnum] The number of items successfully passed to +flush+.
    def buffer_flush(options={})
      buffer_after_fork
      force = options[:force] || options[:final]
      final = options[:final]
      # Work on the state this flush started with. Connectable#reset or
      # drop_messages_on_flush_error can replace @buffer_state while a flush is
      # in progress, and this flush's bookkeeping must not leak into the new one.
      state = @buffer_state

      # final flush will wait for lock, so we are sure to flush out all buffered events
      if options[:final]
        return 0 unless lock_for_final_flush(state)
        # A reset while this flush waited replaced the state; flush what the
        # buffer holds now. The lock is the same object in the new state.
        state = @buffer_state
      elsif ! state[:flush_mutex].try_lock # failed to get lock, another flush already in progress
        return 0
      end

      items_flushed = 0
      @flush_requeued = false
      @attempt_failed = false

      begin
        time_since_last_flush = (Time.now - state[:last_flush])

        return 0 if state[:pending_count] == 0
        # Checked while holding the lock, so a thread that comes here just as
        # another one's attempt fails does not wait as well
        return 0 if (!force || options[:hold_off]) && holding_off?
        return 0 if (!force) &&
           (state[:pending_count] < @buffer_config[:max_items]) &&
           (time_since_last_flush < @buffer_config[:max_interval])

        state[:pending_mutex].synchronize do
          state[:outgoing_items] = state[:pending_items]
          state[:outgoing_count] = state[:pending_count]
          buffer_clear_pending(state)
        end

        @buffer_config[:logger].debug do
          debug_output = {
            :outgoing_count => state[:outgoing_count],
            :time_since_last_flush => time_since_last_flush,
            :outgoing_events => state[:outgoing_items],
            :batch_timeout => @buffer_config[:max_interval],
            :force => force,
            :final => final
          }
          "Flushing output: #{debug_output}"
        end if @buffer_config[:logger]

        state[:outgoing_items].each do |group, events|
          started = monotonic_time
          begin
            if group.nil?
              flush(events,final)
            else
              flush(events, group, final)
            end

            state[:outgoing_items].delete(group)
            events_size = events.size
            state[:outgoing_count] -= events_size
            items_flushed += events_size
            state[:last_flush] = Time.now
            # Records the output put back to retry count as a failed flush,
            # so writers wait buffer_max_interval before trying again.
            state[:last_flush_error] = @flush_requeued ? Time.now : nil
            @attempt_failed ? flush_failed(started) : flush_succeeded

          rescue => e
            state[:last_flush_error] = Time.now
            flush_failed(started)

            @buffer_config[:logger].warn do
              warn_output = {
                :outgoing_count => state[:outgoing_count],
                :exception => e.class.name,
                :backtrace => e.backtrace
              }
              "Failed to flush outgoing items: #{warn_output}"
            end if @buffer_config[:logger]

            if @buffer_config[:has_on_flush_error]
              on_flush_error e
            end

            reset_buffer if @buffer_config[:drop_messages_on_flush_error]
          rescue Exception
            # A timeout around the caller, such as Rack::Timeout, ended the attempt
            flush_failed(started)
            raise
          end
        end

      ensure
        # Whatever was not sent goes back, however the flush ended: a failed
        # send, a raising on_flush_error hook, or close killing the timer,
        # which runs only ensure blocks. After a reset, state is the discarded
        # one, so nothing dropped on purpose comes back.
        begin
          cancel_flush(state)
          yield if block_given?
        ensure
          state[:flush_mutex].unlock
        end
      end

      # Report the records dropped while the buffer was full as soon as a
      # flush makes room, not only on the next log call
      report_dropped_records if items_flushed > 0 && !buffer_full?
      return items_flushed
    end

    # Runs the block while no flush can start, or not at all if one is running.
    def buffer_unless_flushing
      buffer_after_fork
      lock = @buffer_state[:flush_mutex]
      return unless lock.try_lock
      begin
        yield
      ensure
        lock.unlock
      end
    end

    # Including class may implement +finish_connection+, which is called when
    # the process exits, after the final flush.
    def buffer_finish_at_exit
      finish = -> { finish_connection if respond_to?(:finish_connection, true) }
      if @buffer_config[:flush_at_exit]
        buffer_flush(final: true, &finish)
      else
        buffer_unless_flushing(&finish)
      end
    end

    # Stops the flush timer, so a closed device keeps no thread running and
    # does not retry records left over from its final flush. The next
    # buffer_receive starts it again. Never kills the current thread, so it
    # also completes when called from inside a timed flush; that timer exits
    # once the flush returns. Killing a timer that is sending a batch interrupts
    # the send, and buffer_flush puts the batch back.
    def buffer_stop_timer
      # Like every other entry point, so a close in a new process uses that
      # process's timer lock
      buffer_after_fork
      timer = @flush_timer_mutex.synchronize do
        current, @flush_timer_thread = @flush_timer_thread, nil
        current
      end
      timer.kill if timer && timer != Thread.current
    end

    private

    # A final flush waits for a flush that is already running, but for no
    # longer than final_flush_timeout seconds (nil waits forever), so a flush
    # stuck on an unresponsive output cannot keep the process from exiting.
    def lock_for_final_flush(state)
      timeout = @buffer_config[:final_flush_timeout]
      return state[:flush_mutex].lock if timeout.nil?
      deadline = monotonic_time + timeout
      return true if state[:flush_mutex].try_lock
      loop do
        sleep 0.01
        # Checked before trying the lock, so a lock freed only after the
        # deadline does not start a flush that could block again
        if monotonic_time >= deadline
          unsent = [state, @buffer_state].uniq(&:object_id).sum { |s| s[:pending_count] + s[:outgoing_count] }
          on_final_flush_timeout(unsent) if respond_to?(:on_final_flush_timeout)
          return false
        end
        return true if state[:flush_mutex].try_lock
      end
    end

    # A forked process inherits the parent's buffered records, its mutexes and
    # a timer thread that no longer runs. The records are the parent's to
    # send, so the first buffer call in a new process starts an empty buffer
    # with fresh mutexes and its own timer. The exit-time flush therefore
    # never sends the parent's records again.
    # Threads that log for the first time at once in the new process build
    # the new buffer only once.
    def buffer_after_fork
      return if @buffer_pid == Process.pid
      @buffer_fork_mutex.synchronize do
        return if @buffer_pid == Process.pid
        @pending_mutex = nil
        @flush_mutex = nil
        # Replaced, not cleared: the timer code uses it directly, and a thread
        # reading it meanwhile gets a lock either way
        @flush_timer_mutex = Mutex.new
        @flush_timer_thread = nil
        # The parent's overflow episode is not ours to report. The old state
        # stays in place until the new one replaces it, so a thread entering
        # buffer_receive meanwhile never sees no state at all.
        @buffer_state[:full_reported] = false if @buffer_state
        @hold_off_until = nil
        @failing = false
        reset_buffer
      end
    end

    def pending_mutex
      @pending_mutex ||= Mutex.new
    end

    def flush_mutex
      @flush_mutex ||= Mutex.new
    end

    def flush_timer_thread
      @flush_timer_mutex.synchronize do
        # An error that is not a StandardError ends the timer
        @flush_timer_thread = nil unless @flush_timer_thread&.alive?
        @flush_timer_thread ||=
          Thread.new do
            loop do
              break if flush_timer_retired?
              sleep(@buffer_config[:max_interval])
              break if flush_timer_retired?
              begin
                buffer_flush(:force => true)
              rescue
              end
            end
          end
      end
    end

    # A timer thread is retired once close clears @flush_timer_thread or a
    # reset replaces it, and a retired timer exits. Checked under the lock it
    # was started with, so a new timer sees its own assignment.
    def flush_timer_retired?
      @flush_timer_mutex.synchronize { !@flush_timer_thread.equal?(Thread.current) }
    end

    # Never kills the timer from inside itself: called on the timer thread,
    # this keeps the running timer, and reset_buffer reuses it.
    def reset_flush_timer_thread
      @flush_timer_mutex.synchronize do
        return if @flush_timer_thread.nil? || @flush_timer_thread == Thread.current
        @flush_timer_thread.kill
        @flush_timer_thread = nil
      end
    end

    def buffer_refuses?(while_failing)
      return true if buffer_full?
      @failing && !while_failing && @buffer_state[:pending_count] + @buffer_state[:outgoing_count] > 0
    end

    def buffer_send_received
      if @buffer_config[:autoflush]
        buffer_flush(force: true, hold_off: true)
      elsif buffer_full?
        # The record that fills the buffer flushes it
        make_room
      end
    end

    # A writer that finds the buffer full flushes it itself, unless a flush is
    # already running or the last one failed recently (so a down collector does
    # not turn every log call into a connection attempt).
    def make_room
      last_error = @buffer_state[:last_flush_error]
      return if last_error && (Time.now - last_error) < @buffer_config[:max_interval]
      buffer_flush(force: true, hold_off: true)
    end

    # Only the last attempt counts: a quick failure means that the collector
    # answers again, so it ends the hold-off
    def flush_failed(started)
      @failing = true
      now = monotonic_time
      @hold_off_until = now - started >= SLOW_FAILURE ? now + @buffer_config[:max_interval] : nil
    end

    def flush_succeeded
      @failing = false
      @hold_off_until = nil
    end

    def holding_off?
      hold_off_until = @hold_off_until
      hold_off_until && monotonic_time < hold_off_until
    end

    def monotonic_time
      Process.clock_gettime(Process::CLOCK_MONOTONIC)
    end

    # Counts a dropped record in the same step that opens the episode, so a
    # writer that finds room meanwhile cannot report the episode without it.
    def report_full_buffer(dropping = false)
      opened = @buffer_state[:pending_mutex].synchronize do
        @buffer_state[:dropped_count] += 1 if dropping
        first = !@buffer_state[:full_reported]
        @buffer_state[:full_reported] = true
        first
      end
      return unless opened
      on_full_buffer_receive(
        :pending => @buffer_state[:pending_count],
        :outgoing => @buffer_state[:outgoing_count]
      ) if @buffer_config[:has_on_full_buffer_receive]
    end

    def report_dropped_records
      return unless @buffer_state[:full_reported]
      dropped = @buffer_state[:pending_mutex].synchronize do
        count = @buffer_state[:dropped_count]
        @buffer_state[:dropped_count] = 0
        @buffer_state[:full_reported] = false
        count
      end
      on_buffer_drops(dropped) if dropped > 0 && respond_to?(:on_buffer_drops, true)
    end

    def buffer_clear_pending(state = @buffer_state)
      state[:pending_items] = Hash.new { |h, k| h[k] = [] }
      state[:pending_count] = 0
    end

    def buffer_clear_outgoing(state = @buffer_state)
      state[:outgoing_items] = Hash.new { |h, k| h[k] = [] }
      state[:outgoing_count] = 0
    end

    # Puts the items that were not sent back into the pending queue. Counts the
    # items themselves, because a killed flush can leave outgoing_count behind.
    def cancel_flush(state = @buffer_state)
      state[:pending_mutex].synchronize do
        state[:outgoing_items].each do |group, items|
          state[:pending_items][group].concat items
          state[:pending_count] += items.size
        end
      end
      buffer_clear_outgoing(state)
    end
  end
end
