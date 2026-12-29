module LogStashLogger
  module Device
    class Balancer < Base
      attr_reader :devices

      def initialize(opts)
        super
        @io = self
        @devices = create_devices(opts)
        self.class.delegate_to_all(:close, :close!, :flush, :reset, :reopen)
      end

      # Sends the message to one randomly chosen output, or to another one if
      # that output raises, which is reported through error_logger, or is a
      # buffered output that is failing or full. The records a buffered output
      # has accepted stay with it: they may have been sent in part.
      def write(message)
        first = select_device
        outputs = [first] + (devices - [first]).shuffle
        return if outputs.any? { |device| hand_over(device, message) }

        buffered = outputs.select { |device| buffered?(device) }
        write_to_buffer(buffered, message) unless buffered.empty?
        nil
      end

      private

      # No output takes the message as usual. Keeps it in any buffer with room,
      # preferably of an output that works. If all are full, one of them drops
      # and reports it, unless an output is set to wait for room.
      def write_to_buffer(outputs, message)
        loop do
          working, failing = outputs.partition { |device| !device.buffer_failing? }
          # A log call tests a failing output only if none works
          outputs = working + failing
          return if outputs.any? { |device| hand_over(device, message, while_failing: true, test: working.empty?) }

          waiting = outputs.find(&:buffer_waits_when_full?)
          return report_errors(outputs.first) { outputs.first.write(message) } unless waiting
          report_errors(waiting) { waiting.buffer_wait_for_room }
        end
      end

      # Returns whether the output has taken the message. An error after a
      # buffered output has taken it must not send it to another one as well.
      def hand_over(device, message, while_failing: false, test: false)
        return report_errors(device) { device.write(message); true } unless buffered?(device)
        return false unless report_errors(device) { device.offer(message, while_failing: while_failing) }

        report_errors(device) { device.buffer_send_offered } if test || !device.buffer_failing?
        true
      end

      # An output with a write of its own is called through that
      def buffered?(device)
        device.is_a?(Connectable) && device.method(:write).owner == Connectable
      end

      # Returns nil if the block raises
      def report_errors(device)
        yield
      rescue => e
        log_device_error(device, e)
        nil
      end

      # Top-level options apply to every output; an output's own options win.
      def create_devices(opts)
        output_configurations = opts.delete(:outputs)
        output_configurations.map do |device_opts|
          Device.new(opts.merge(device_opts))
        end
      end

      # Every output receives the call; an error from one output is reported
      # through error_logger and does not stop the others.
      def self.delegate_to_all(*methods)
        methods.each do |m|
          define_method(m) do |*args, **opts|
            devices.each do |device|
              begin
                device.send(m, *args, **opts)
              rescue => e
                log_device_error(device, e)
              end
            end
          end
        end
      end

      def select_device
        devices.sample
      end

      # Reports an output's error. An error_logger that raises must not stop
      # the failover or the other outputs, so the report goes to stderr
      # instead.
      def log_device_error(device, e)
        message = "[#{self.class}] #{device.class} - #{e.class} - #{e.message}"
        begin
          error_logger.error message
        rescue => logger_error
          warn("#{message} (error_logger failed: #{logger_error.class})") rescue nil
        end
      end
    end
  end
end
