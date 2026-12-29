require 'monitor'
require 'fileutils'
module LogStashLogger
  module Device
    class File < Base
      def initialize(opts)
        super
        # Held while a thread uses, closes or replaces the file. The Logger's own
        # lock can be held at that time, so nothing that may log, such as
        # error_logger, can be called with this one: that could be a deadlock.
        @file_lock = Monitor.new
        # On by default, as in Ruby's own Logger. Otherwise Ruby holds records
        # in memory, and a process forked meanwhile writes them again.
        @sync = true if @sync.nil?
        @path = opts[:path] || fail(ArgumentError, "Path is required")
        @shift_age = opts[:shift_age]
        @shift_size = opts[:shift_size]
        @shift_period_suffix = opts[:shift_period_suffix]
        @use_log_device = opts.key?(:shift_age) || opts.key?(:shift_size) || opts.key?(:shift_period_suffix)
        open
      end

      def open
        unless ::File.exist? ::File.dirname @path
          ::FileUtils.mkdir_p ::File.dirname @path
        end

        if @use_log_device
          require 'logger'
          log_device_options = { binmode: true }
          log_device_options[:shift_age] = @shift_age unless @shift_age.nil?
          log_device_options[:shift_size] = @shift_size unless @shift_size.nil?
          log_device_options[:shift_period_suffix] = @shift_period_suffix unless @shift_period_suffix.nil?
          @io = ::Logger::LogDevice.new(@path, **log_device_options)
          @io.dev.sync = sync
        else
          @io = ::File.open @path, ::File::WRONLY | ::File::APPEND | ::File::CREAT
          @io.binmode
          @io.sync = sync
        end
      end

      # Closes and reopens the file, so a forked process gets its own file
      # descriptor and keeps writing to the same path. A failed reopen is
      # reported through error_logger; the next write tries again.
      def reset
        errors = with_file_lock { [error_from { close! }, error_from { open }] }
        errors.compact.each { |e| log_error(e) }
      end

      def reopen
        reset
      end

      # Forgets the file before closing it, so a process that is forked meanwhile
      # opens its own.
      def close!
        with_file_lock do
          io, @io = @io, nil
          io&.close
        end
      end

      # LogDevice has no flush, so this flushes the file it writes to. Its lock
      # is not needed, because it rotates the file only during a write. A
      # rotation that failed leaves the file closed, with nothing to flush.
      def flush(force: false)
        with_file_lock do
          file = to_io
          file.flush unless file.nil? || file.closed?
        end
      end

      def to_io
        io = @io
        io.respond_to?(:dev) ? io.dev : io
      end

      private

      # Reopens the file when it has no open handle (after close, or after a
      # reset whose reopen failed) instead of failing on a nil handle.
      def write_to_io(message)
        with_file_lock do
          open if @io.nil?
          super
        end
      end

      # A signal handler cannot wait for a lock, so there the block runs without
      # it, as in Ruby's LogDevice#close.
      def with_file_lock
        locked = false
        @file_lock.synchronize do
          locked = true
          yield
        end
      rescue ThreadError
        raise if locked
        yield
      end

      def error_from
        yield
        nil
      rescue => e
        e
      end
    end
  end
end
