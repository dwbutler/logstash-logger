# Adapted from:
# https://github.com/rails/activerecord-session_store/blob/master/lib/active_record/session_store/extension/logger_silencer.rb
# https://github.com/rails/rails/pull/16885

require 'thread'

# Add support for Rails-style logger silencing. Thread-safe and no dependencies.
#
# Setup:
#   logger = Logger.new(STDOUT)
#   logger.extend(LogStashLogger::SilencedLogging)
#
# Usage:
#
#   logger.silence do
#     ...
#   end
#
module LogStashLogger
  module SilencedLogging
    def self.extended(logger)
      class << logger
        attr_accessor :silencer
        alias_method :level_without_thread_safety, :level
        alias_method :level, :level_with_thread_safety
        alias_method :add_without_thread_safety, :add
        alias_method :add, :add_with_thread_safety

        Logger::Severity.constants.each do |severity|
          instance_eval <<-EOT, __FILE__, __LINE__ + 1
            def #{severity.downcase}?                # def debug?
              Logger::#{severity} >= level           #   DEBUG >= level
            end                                      # end
          EOT
        end
      end

      logger.instance_eval do
        self.silencer = true
      end
    end

    def thread_level
      Thread.current[thread_hash_level_key]
    end

    def thread_level=(level)
      Thread.current[thread_hash_level_key] = level
    end

    # ActiveSupport::BroadcastLogger, which wraps Rails.logger on Rails 7.1 and
    # later, silences the loggers it wraps by setting local_level= on each one
    # that responds to it rather than calling their silence. local_level and
    # local_level= map that interface onto thread_level, and accept the same
    # values as ActiveSupport::LoggerThreadSafeLevel: an Integer severity, a
    # Symbol such as :error, or nil to clear the temporary level.
    def local_level
      thread_level
    end

    def local_level=(level)
      self.thread_level =
        case level
        when Integer, nil
          level
        when Symbol
          ::Logger::Severity.const_get(level.to_s.upcase)
        else
          raise ArgumentError, "Invalid log level: #{level.inspect}"
        end
    end

    def level_with_thread_safety
      thread_level || level_without_thread_safety
    end

    def add_with_thread_safety(severity, message = nil, progname = nil, &block)
      if (defined?(@logdev) && @logdev.nil?) || (severity || ::Logger::UNKNOWN) < level
        true
      else
        add_without_thread_safety(severity, message, progname, &block)
      end
    end

    # Silences the logger for the duration of the block, then restores the
    # temporary level that was in effect before it, so a nested silence does
    # not end an enclosing one.
    def silence(temporary_level = Logger::ERROR)
      if silencer
        previous_level = thread_level
        begin
          self.thread_level = temporary_level
          yield self
        ensure
          self.thread_level = previous_level
        end
      else
        yield self
      end
    end

    private

    def thread_hash_level_key
      @thread_hash_level_key ||= :"ThreadSafeLogger##{object_id}@level"
    end
  end
end
