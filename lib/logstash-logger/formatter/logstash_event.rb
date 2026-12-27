module LogStashLogger
  module Formatter
    # Returns the LogStash::Event itself, for code that reads or changes it.
    # Outputs write its text, which is the record :json_lines would write.
    class LogStashEvent < Base
      # LogStash::Event#to_s needs a Time in @timestamp, which is a String by
      # now, and would leave out most fields.
      module JsonLine
        attr_writer :line_formatter

        def to_s
          @line_formatter.line(self)
        end
      end

      # The text of an event this formatter returned, with its current fields.
      # Works on a copy, because repairing invalid bytes replaces the fields.
      def line(event)
        json_lines = JsonLines.new(error_logger: error_logger)
        copy = event.dup.tap { |dup| dup.overwrite(event.to_hash.dup) }
        json_lines.send(:format_event, copy)
      rescue StandardError => e
        log_error(e)
        json_lines.send(:fallback_event, event['severity'.freeze], Time.now, nil, e).to_s
      end

      private

      def format_event(event)
        event.extend(JsonLine)
        event.line_formatter = self
        event
      end
    end
  end
end
