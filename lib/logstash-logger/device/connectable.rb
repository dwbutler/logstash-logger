require 'logstash-logger/buffer'

module LogStashLogger
  module Device
    class Connectable < Base
      include LogStashLogger::Buffer

      DEFAULT_FINAL_FLUSH_TIMEOUT = 10

      attr_accessor :buffer_logger

      def initialize(opts = {})
        super
        @io_pid = Process.pid
        @fork_mutex = Mutex.new

        @buffer_group = nil
        @buffer_max_items = parse_buffer_max_items(opts[:buffer_max_items])
        @buffer_max_interval = parse_buffer_max_interval(opts[:buffer_max_interval])
        @drop_messages_on_flush_error =
          if opts.key?(:drop_messages_on_flush_error)
            parse_boolean(opts.delete(:drop_messages_on_flush_error))
          else
            false
          end

        @drop_messages_on_full_buffer =
          if opts.key?(:drop_messages_on_full_buffer)
            parse_boolean(opts.delete(:drop_messages_on_full_buffer))
          else
            true
          end

        @buffer_flush_at_exit =
          if opts.key?(:buffer_flush_at_exit)
            parse_boolean(opts.delete(:buffer_flush_at_exit))
          else
            true
          end

        @buffer_logger = opts[:buffer_logger]

        # Deleted from opts so outputs that forward their options (Redis) never
        # receive it.
        @final_flush_timeout = parse_timeout(:final_flush_timeout,
          opts.key?(:final_flush_timeout) ? opts.delete(:final_flush_timeout) : DEFAULT_FINAL_FLUSH_TIMEOUT)

        # Optional cap on the size of a single formatted record. Off by default.
        # Deleted from opts so outputs that forward their options (Redis) never
        # receive it.
        @max_record_bytes = parse_max_record_bytes(opts.delete(:max_record_bytes))

        buffer_initialize(
          max_items: @buffer_max_items,
          max_interval: @buffer_max_interval,
          logger: buffer_logger,
          autoflush: @sync,
          drop_messages_on_flush_error: @drop_messages_on_flush_error,
          drop_messages_on_full_buffer: @drop_messages_on_full_buffer,
          flush_at_exit: @buffer_flush_at_exit,
          final_flush_timeout: @final_flush_timeout
        )
      end

      def write(message)
        message = prepare_record(message)
        buffer_receive(message, @buffer_group) unless message.nil?
      end

      # Like #write, for a balancer: returns false if this output does not take
      # the message now, so that it can go to another one. See
      # Buffer#buffer_offer.
      def offer(message, while_failing: false)
        message = prepare_record(message)
        message.nil? || buffer_offer(message, @buffer_group, while_failing: while_failing)
      end

      # Without arguments, flushes only when a batch is due: Rails calls this after every request.
      # With force: true, sends everything now, after waiting for a running flush as #close does.
      # The buffer calls this too, with a batch: flush(records, final) or flush(records, group, final).
      def flush(*args, force: false)
        if args.empty?
          force ? buffer_flush(final: true) { flush_io } : buffer_flush
        else
          messages, group = *args
          write_batch(messages, group)
        end
      end

      def on_full_buffer_receive(data)
        log_warning("Buffer Full - #{data}")
      end

      def on_final_flush_timeout(pending)
        log_warning("final flush gave up after #{@final_flush_timeout} seconds waiting for a running flush; #{pending} records were not sent")
      end

      def on_buffer_drops(count)
        log_warning("Dropped #{count} records because the buffer was full")
      end

      # After the optional final flush, stops the flush timer and closes the
      # connection. A closed device can be used again: the next write
      # reconnects and restarts the timer. Records the final flush could not
      # send stay in the buffer for the next flush. A connection that a flush is
      # still stuck on is closed at once, without finish_connection.
      def close(opts = {})
        begin
          if opts.fetch(:flush, true)
            buffer_flush(final: true) { finish_connection }
          else
            buffer_unless_flushing { finish_connection }
          end
        rescue => e
          # A raising on_flush_error hook or buffer logger must not keep
          # the timer running or the connection open
          log_error(e)
        end
        buffer_stop_timer

        super
      end

      def to_io
        with_connection do
          super
        end
      end

      def connected?
        forget_connection_after_fork
        !!@io
      end

      def io
        forget_connection_after_fork
        super
      end

      # Each output's connect replaces @io and its close! can talk to the
      # server (a TLS close_notify, a Redis QUIT), so in a forked process both
      # first release an inherited connection.
      module ForkSafeConnection
        def connect
          forget_connection_after_fork
          super
        end

        def close!
          forget_connection_after_fork
          super
        end
      end

      def self.inherited(subclass)
        super
        subclass.prepend(ForkSafeConnection)
      end

      def write_one(message)
        with_connection do
          super
        end
      end

      def write_batch(messages, group = nil)
        with_connection do
          super
        end
      end

      # Implemented by subclasses
      def connect
        fail NotImplementedError
      end

      def reset
        @hold_off_until = nil
        @failing = false
        reset_buffer
        disconnect
      end

      def reconnect
        disconnect
        connect
      end

      private

      # The record to buffer, or nil if there is none or it is too large
      def prepare_record(message)
        return if message.nil?
        # Clients such as Redis and Kafka accept only Strings, and a buffered
        # record must not change after it was logged
        message = message.to_s if message.is_a?(LogStash::Event)
        if @max_record_bytes
          size = message.to_s.bytesize
          if size > @max_record_bytes
            log_warning("dropping a record of #{size} bytes: over max_record_bytes (#{@max_record_bytes})")
            return
          end
        end
        message
      end

      # Called by #close and when the process exits, once everything is written.
      # Outputs whose connection needs more than a plain close to deliver what
      # was written implement it. Never called to recover from an error.
      def finish_connection
      end

      # Drops the connection but keeps the buffer running, so the next flush
      # reconnects. Used to recover from errors; #close also stops the timer.
      def disconnect
        close!
      rescue => e
        log_error(e)
      end

      # With sync: false, Ruby can still hold records that were written to the
      # socket. Never touches a connection inherited from a parent process.
      def flush_io
        return unless @io_pid == Process.pid && @io.respond_to?(:flush)
        with_connection { @io.flush }
      rescue StandardError
        nil # with_connection has reported it
      end

      # A forked process shares the parent's connection. Writing to it, or
      # closing it in a way that talks to the peer (a TLS close_notify, a
      # Redis QUIT), would mix with or end the parent's stream. So the new
      # process only releases its copy and opens its own connection.
      # One thread releases the inherited connection; the new pid is recorded
      # last, so no thread sees it while parent objects are still in place.
      def forget_connection_after_fork
        return if @io_pid == Process.pid
        @fork_mutex.synchronize do
          return if @io_pid == Process.pid
          inherited, @io = @io, nil
          release_inherited_connection(inherited)
          @io_pid = Process.pid
        end
      end

      # Closes this process's file descriptor without sending anything on it;
      # the connection stays open in the parent. Objects that are not IOs
      # (client libraries) are only dropped.
      def release_inherited_connection(io)
        return unless io
        raw = io.respond_to?(:to_io) ? io.to_io : io
        raw.close if raw.is_a?(::IO)
      rescue StandardError
        nil
      end

      # A timeout in seconds, or nil for no timeout. Strings are accepted
      # because options given in a URI query arrive as strings.
      def parse_timeout(name, value)
        return nil if value.nil?
        seconds = value.is_a?(String) ? Float(value) : value
        raise TypeError unless seconds.is_a?(Numeric) && seconds > 0
        seconds
      rescue TypeError, ArgumentError
        raise ArgumentError, "#{name} must be a positive number of seconds or nil: #{value.inspect}"
      end

      def parse_max_record_bytes(value)
        return nil if value.nil? || value.to_s.strip.empty?
        bytes = Integer(value)
        raise ArgumentError, "max_record_bytes must be a positive number of bytes: #{value.inspect}" unless bytes > 0
        bytes
      rescue TypeError
        raise ArgumentError, "max_record_bytes must be a positive number of bytes: #{value.inspect}"
      end

      # Records to hold before flushing, or nil for the buffer's default. Only
      # Strings are converted, always as decimal: Integer("010") alone is 8.
      def parse_buffer_max_items(value)
        return nil if !value || value.to_s.strip.empty?
        items = value.is_a?(String) ? Integer(value, 10) : value
        raise TypeError unless items.is_a?(Numeric)
        items
      rescue TypeError, ArgumentError
        raise ArgumentError, "buffer_max_items must be a whole number: #{value.inspect}"
      end

      # Seconds between flushes, or nil for the buffer's default. Only Strings
      # are converted: ENV and URI query values arrive as strings.
      def parse_buffer_max_interval(value)
        return nil if !value || value.to_s.strip.empty?
        seconds = value.is_a?(String) ? Float(value) : value
        raise TypeError unless seconds.is_a?(Numeric)
        seconds
      rescue TypeError, ArgumentError
        raise ArgumentError, "buffer_max_interval must be a number of seconds: #{value.inspect}"
      end

      public

      # Ensure the block is executed with a valid connection
      def with_connection()
        connect unless connected?
        yield
      rescue => e
        log_error(e)
        disconnect
        raise
      end
    end
  end
end
