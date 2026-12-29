require 'fileutils'
require 'logger'
module LogStashLogger
  module Device
    class File < Base
      # LogDevice starts each new file with a comment, which a collector cannot
      # parse as a record. The skip_header option of logger 1.7.0 leaves it out.
      # Every release from 1.4.2 to 1.6.6 writes it with this private method.
      class HeaderlessLogDevice < ::Logger::LogDevice
        private

        def add_log_header(_file)
        end
      end

      SKIP_HEADER_OPTION = ::Logger::LogDevice.instance_method(:initialize).parameters.include?([:key, :skip_header])
      private_constant :SKIP_HEADER_OPTION

      def initialize(opts)
        super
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
          log_device_options = { binmode: true }
          log_device_options[:shift_age] = @shift_age unless @shift_age.nil?
          log_device_options[:shift_size] = @shift_size unless @shift_size.nil?
          log_device_options[:shift_period_suffix] = @shift_period_suffix unless @shift_period_suffix.nil?
          @io = if SKIP_HEADER_OPTION
            ::Logger::LogDevice.new(@path, skip_header: true, **log_device_options)
          else
            HeaderlessLogDevice.new(@path, **log_device_options)
          end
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
        close
        open
      rescue => e
        log_error(e)
      end

      def reopen
        reset
      end

      # LogDevice has no flush, so this flushes the file it writes to. The lock
      # keeps another thread from rotating the file meanwhile. A rotation that
      # failed leaves the file closed, with nothing to flush.
      def flush(force: false)
        log_device = @io
        return super unless log_device.is_a?(::Logger::LogDevice)

        log_device.synchronize do
          log_device.dev.flush unless log_device.dev.closed?
        end
      end

      # Reopens the file when it has no open handle (after close, or after a
      # reset whose reopen failed) instead of failing on a nil handle.
      def write_one(message)
        open if @io.nil?
        super
      end

      def to_io
        @io.respond_to?(:dev) ? @io.dev : @io
      end
    end
  end
end
