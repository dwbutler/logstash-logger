module LogStashLogger
  module Device
    class Base
      attr_reader :io
      attr_accessor :sync
      attr_accessor :error_logger

      def initialize(opts={})
        @sync = parse_boolean(opts[:sync])
        @error_logger = opts.fetch(:error_logger, LogStashLogger.configuration.default_error_logger)
      end

      def to_io
        @io
      end

      def write(message)
        write_one(message) unless message.nil?
      end

      def write_one(message)
        write_to_io(message)
      rescue => e
        if unrecoverable_error?(e)
          log_error(e)
          log_warning("unrecoverable error, aborting write")
        else
          raise
        end
      end

      def write_batch(messages, _group = nil)
        messages.each do |message|
          write_one(message)
        end
      end

      # Nothing is buffered here, so force: true changes nothing. Connectable
      # overrides this.
      def flush(force: false)
        @io && @io.flush
      end

      def reset
        close
      end

      # Called by Logger#reopen. Only outputs with a file have something to open
      # again. Unlike reset, it must not drop buffered records.
      def reopen
      end

      def close(_opts = {})
        close!
      rescue => e
        log_error(e)
      end

      def close!
        @io && @io.close
      ensure
        @io = nil
      end

      def unrecoverable_error?(e)
        e.is_a?(JSON::GeneratorError)
      end

      private

      # Values from a URI or ENV arrive as Strings, and "false" is a true value
      # in Ruby. Any String but "false" is true; other values are left alone.
      def parse_boolean(value)
        value.is_a?(String) ? !value.strip.casecmp?('false') : value
      end

      def write_to_io(message)
        @io.write(message)
      end

      def log_error(e)
        error_logger.error "[#{self.class}] #{e.class} - #{e.message}"
      end

      def log_warning(message)
        error_logger.warn("[#{self.class}] #{message}")
      end
    end
  end
end
