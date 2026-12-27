module LogStashLogger
  class << self
    # Every block changes the same configuration, so settings add up.
    def configure
      @configuration ||= Configuration.new
      yield @configuration if block_given?
      @configuration
    end

    alias :configuration :configure
  end

  class Configuration
    attr_accessor :customize_event_block
    attr_accessor :max_message_size
    attr_accessor :default_error_logger
    attr_accessor :trust_message_fields

    def initialize(*_args)
      @customize_event_block = nil
      @default_error_logger = Logger.new($stderr)
      @trust_message_fields = false

      yield self if block_given?
    end

    def customize_event(&block)
      @customize_event_block = block
    end

  end
end
