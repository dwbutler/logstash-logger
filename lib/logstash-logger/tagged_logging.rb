module LogStashLogger
  # Shamelessly copied from ActiveSupport::TaggedLogging
  module TaggedLogging
    # The tags of the current thread, shared by all formatters
    def self.thread_tags
      Thread.current[:logstash_logger_tags] ||= []
    end

    def self.non_empty(tags)
      tags.flatten.compact.reject { |t| t.respond_to?(:empty?) && t.empty? }
    end

    # Without a block, returns a logger that adds the tags to every record. A
    # formatter without tag methods, such as one set with formatter=, logs
    # without tags here and in the methods below.
    def tagged(*tags)
      return tagged_copy(tags) unless block_given?
      return yield(self) unless formatter.respond_to?(:tagged)

      formatter.tagged(*tags) { yield self }
    end

    # Rails calls this at the start of a request to add config.log_tags, and
    # pop_tags with the number of returned tags at the end.
    def push_tags(*tags)
      formatter.respond_to?(:push_tags) ? formatter.push_tags(*tags) : []
    end

    def pop_tags(count = 1)
      formatter.respond_to?(:pop_tags) ? formatter.pop_tags(count) : []
    end

    def clear_tags!
      formatter.clear_tags! if formatter.respond_to?(:clear_tags!)
    end

    def flush(**options)
      formatter.clear_tags!
      super if defined?(super)
    end

    private

    # The copy writes to the same device. Its formatter has its own tags,
    # starting with the ones in effect now, as in ActiveSupport.
    def tagged_copy(tags)
      return self unless formatter.respond_to?(:push_tags)

      # A formatter extended with ActiveSupport's module keeps its tags there
      own_tags = formatter.respond_to?(:tag_stack) ? ::ActiveSupport::TaggedLogging::LocalTagStorage : OwnTags
      clone.tap do |logger|
        logger.formatter = formatter.clone.extend(own_tags)
        logger.push_tags(*formatter.current_tags, *tags)
      end
    end

    module Formatter
      def tagged(*tags)
        new_tags = push_tags(*tags)
        yield self
      ensure
        pop_tags(new_tags.size)
      end

      def push_tags(*tags)
        TaggedLogging.non_empty(tags).tap do |new_tags|
          current_tags.concat new_tags
        end
      end

      def pop_tags(size = 1)
        current_tags.pop size
      end

      def clear_tags!
        current_tags.clear
      end

      def current_tags
        TaggedLogging.thread_tags
      end
    end

    # Tag methods of a logger that passes its calls on to several others: a
    # MultiLogger, and Rails' BroadcastLogger (see the Railtie). Loggers from this
    # library share the tags of the thread, so only one of them gets a new tag.
    module LoggerGroup
      # Returns the added tags, not one result per logger: Rails removes as many
      # tags after a request as this returned. What the loggers return is not
      # used, because a logger from elsewhere can return anything.
      def push_tags(*tags)
        loggers = LoggerGroup.taggable_loggers(self)
        return [] if loggers.empty?

        LoggerGroup.present(tags).tap do |present_tags|
          loggers.each { |logger| logger.push_tags(*present_tags) }
        end
      end

      def pop_tags(count = 1)
        LoggerGroup.taggable_loggers(self).each { |logger| logger.pop_tags(count) if logger.respond_to?(:pop_tags) }
      end

      # Without the tags that a logger of ActiveSupport leaves out, such as false
      # and spaces, so that every list gets the same number of tags
      def self.present(tags)
        TaggedLogging.non_empty(tags).reject do |tag|
          tag.respond_to?(:blank?) && tag.blank?
        rescue ArgumentError
          false # a String with invalid bytes, which is not blank
        end
      end

      # One logger for each list of tags
      def self.taggable_loggers(group)
        taggable = members(group).select { |logger| logger.respond_to?(:push_tags) }
        taggable.uniq { |logger| tag_list(logger).__id__ }
      end

      # Only these two kinds of loggers are known to keep their tags in the
      # formatter. Any other logger, which may not even have a formatter, counts
      # as one with a list of its own.
      def self.tag_list(logger)
        return logger unless logger.is_a?(TaggedLogging) ||
          (defined?(::ActiveSupport::TaggedLogging) && logger.is_a?(::ActiveSupport::TaggedLogging))

        formatter = logger.formatter
        tags = formatter.current_tags if formatter.respond_to?(:current_tags)
        tags.is_a?(Array) ? tags : logger
      end

      def self.members(logger)
        case logger
        when MultiLogger then logger.loggers.flat_map { |member| members(member) }
        when broadcast_logger then logger.broadcasts.flat_map { |member| members(member) }
        else [logger]
        end
      end

      # Matches nothing without ActiveSupport
      def self.broadcast_logger
        defined?(::ActiveSupport::BroadcastLogger) ? ::ActiveSupport::BroadcastLogger : ->(_logger) { false }
      end
      private_class_method :tag_list, :members, :broadcast_logger
    end

    # Extends a formatter to keep its tags in itself instead of in the thread
    module OwnTags
      attr_reader :current_tags

      def self.extended(formatter)
        formatter.instance_variable_set(:@current_tags, [])
      end
    end
  end
end
