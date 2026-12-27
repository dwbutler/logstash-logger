# Adapted from https://github.com/ffmike/multilogger
module LogStashLogger
  class MultiLogger < ::Logger
    # Array of Loggers to be logged to. These can be anything that acts reasonably like a Logger.
    attr_accessor :loggers

    def level=(value)
      super
      @loggers.each do |logger|
        logger.level = value
      end
    end

    def progname=(value)
      super
      @loggers.each do |logger|
        logger.progname = value
      end
    end

    def datetime_format=(datetime_format)
      super
      @loggers.each do |logger|
        logger.datetime_format = datetime_format
      end
    end

    def formatter=(formatter)
      super
      @loggers.each do |logger|
        logger.formatter ||= formatter
      end
    end

    def silence(temporary_level = ::Logger::ERROR, &block)
      silenceable_loggers = @loggers.select do |logger|
        logger.respond_to?(:silence)
      end

      silence_loggers(temporary_level, silenceable_loggers, &block)
    end

    # ActiveSupport::BroadcastLogger silences the loggers it wraps through
    # local_level=, so pass it on to each logger that supports it.
    def local_level=(level)
      @loggers.each do |logger|
        logger.local_level = level if logger.respond_to?(:local_level=)
      end
    end

    def local_level
      logger = @loggers.find { |l| l.respond_to?(:local_level) }
      logger && logger.local_level
    end

    def silence_loggers(temporary_level = ::Logger::ERROR, silenceable_loggers, &block)
      return yield(self) if silenceable_loggers.empty?

      silenceable_loggers.shift.silence(temporary_level) do
        silence_loggers(temporary_level, silenceable_loggers, &block)
      end
    end
    private :silence_loggers

    def tagged(*tags, &block)
      return tagged_copy(tags) unless block

      taggable_loggers = @loggers.select do |logger|
        logger.respond_to?(:tagged)
      end

      tag_loggers(tags, taggable_loggers, &block)
    end

    def tag_loggers(tags, taggable_loggers, &block)
      return yield(self) if taggable_loggers.empty?

      taggable_loggers.shift.tagged(*tags) do
        tag_loggers(tags, taggable_loggers, &block)
      end
    end
    private :tag_loggers

    def tagged_copy(tags)
      clone.tap do |copy|
        copy.loggers = @loggers.map { |logger| logger.respond_to?(:tagged) ? logger.tagged(*tags) : logger }
      end
    end
    private :tagged_copy

    # Returns the added tags, not one result per logger: Rails removes as many
    # tags after a request as this returned.
    def push_tags(*tags)
      loggers_by_tag_list.map { |logger| logger.push_tags(*tags) }.max_by(&:size) || []
    end

    def pop_tags(count = 1)
      loggers_by_tag_list.each { |logger| logger.pop_tags(count) }
    end

    # One logger for each list of tags. Loggers from this library share the
    # list of the thread, so a tag must be added to only one of them.
    def loggers_by_tag_list
      taggable_loggers = @loggers.flat_map do |logger|
        next logger.loggers_by_tag_list if logger.is_a?(MultiLogger)
        logger.respond_to?(:push_tags) ? [logger] : []
      end

      taggable_loggers.uniq do |logger|
        formatter = logger.formatter
        formatter.respond_to?(:current_tags) ? formatter.current_tags.object_id : logger.object_id
      end
    end
    protected :loggers_by_tag_list

    # Without force, passes flush on as method_missing would. With force: true,
    # an error from one logger is reported and does not stop the others, and a
    # logger that is not from this library gets a plain flush.
    def flush(force: false)
      @loggers.each do |logger|
        next unless logger.respond_to?(:flush)
        force ? force_flush(logger) : logger.flush
      end
    end

    def force_flush(logger)
      case logger
      when LogStashLogger, MultiLogger then logger.flush(force: true)
      else logger.flush
      end
    rescue => e
      report_flush_error(logger, e)
    end
    private :force_flush

    # An error_logger that raises must not stop the other loggers either
    def report_flush_error(logger, e)
      message = "[#{self.class}] #{logger.class} - #{e.class} - #{e.message}"
      device = logger.device if logger.respond_to?(:device)
      error_logger = device.respond_to?(:error_logger) ? device.error_logger : LogStashLogger.configuration.default_error_logger
      error_logger.error(message)
    rescue => logger_error
      Kernel.warn("#{message} (error_logger failed: #{logger_error.class})") rescue nil
    end
    private :report_flush_error

    # Any method not defined on standard Logger class, just send it on to anyone who will listen
    def method_missing(name, *args, &block)
      @loggers.each do |logger|
        if logger.respond_to?(name)
          logger.send(name, *args, &block)
        end
      end
    end

    # Callers such as ActiveSupport::BroadcastLogger check respond_to? before
    # forwarding a method, so report the methods method_missing passes on.
    def respond_to_missing?(name, include_private = false)
      @loggers.any? { |logger| logger.respond_to?(name) } || super
    end

    #
    # === Synopsis
    #
    #   MultiLogger.new([logger1, logger2])
    #
    # === Args
    #
    # +loggers+::
    #   An array of loggers. Each one gets every message that is sent to the MultiLogger instance
    #
    # === Description
    #
    # Create an instance.
    #
    def initialize(loggers)
      @loggers = []
      super(nil)
      @loggers = Array(loggers)
    end

    # Methods that write to logs just write to each contained logger in turn
    def add(severity, message = nil, progname = nil, &block)
      @loggers.each do |logger|
        logger.add(severity, message, progname, &block)
      end
    end
    alias log add

    def <<(msg)
      @loggers.each do |logger|
        logger << msg
      end
    end

    def debug(progname = nil, &block)
      @loggers.each do |logger|
        logger.debug(progname, &block)
      end
    end

    def info(progname = nil, &block)
      @loggers.each do |logger|
        logger.info(progname, &block)
      end
    end

    def warn(progname = nil, &block)
      @loggers.each do |logger|
        logger.warn(progname, &block)
      end
    end

    def error(progname = nil, &block)
      @loggers.each do |logger|
        logger.error(progname, &block)
      end
    end

    def fatal(progname = nil, &block)
      @loggers.each do |logger|
        logger.fatal(progname, &block)
      end
    end

    def unknown(progname = nil, &block)
      @loggers.each do |logger|
        logger.unknown(progname, &block)
      end
    end

    def close
      @loggers.each do |logger|
        logger.close if logger.respond_to?(:close)
      end
    end
  end
end
