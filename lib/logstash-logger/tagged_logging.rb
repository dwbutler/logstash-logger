module LogStashLogger
  # Shamelessly copied from ActiveSupport::TaggedLogging
  module TaggedLogging
    # The tags of the current thread, shared by all formatters
    def self.thread_tags
      Thread.current[:logstash_logger_tags] ||= []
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
        non_empty_tags = tags.flatten.compact.reject { |t| t.respond_to?(:empty?) && t.empty? }

        non_empty_tags.tap do |new_tags|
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

    # Extends a formatter to keep its tags in itself instead of in the thread
    module OwnTags
      attr_reader :current_tags

      def self.extended(formatter)
        formatter.instance_variable_set(:@current_tags, [])
      end
    end
  end
end
