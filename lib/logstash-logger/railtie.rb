require 'rails/railtie'

module LogStashLogger
  def self.setup(app)
    return unless app.config.logstash.present?

    logger_options = app.config.logstash

    sanitized_logger_options = if logger_options.is_a?(Array)
                                 # One output per entry
                                 outputs = logger_options.map do |opts|
                                   sanitize_logger_options(app, opts)
                                 end
                                 {type: :multi_logger, outputs: outputs}
                               else
                                 sanitize_logger_options(app, logger_options)
                               end

    logger = LogStashLogger.new(sanitized_logger_options)

    logger.level = ::Logger.const_get(app.config.log_level.to_s.upcase)

    app.config.logger = logger
  end

  def self.sanitize_logger_options(app, logger_options)
    # Convert logger options to OrderedOptions if regular Hash
    logger_options = ActiveSupport::OrderedOptions.new.merge(logger_options)

    if (parsed_uri_options = LogStashLogger::Device.parse_uri_config(logger_options))
      logger_options.delete(:uri)
      logger_options.merge!(parsed_uri_options)
    end

    if logger_options.type.to_s == 'file'
      logger_options.path ||= app.config.paths["log"].first
    end

    if app.config.respond_to?(:autoflush_log)
      logger_options.sync = app.config.autoflush_log
    end

    logger_options
  end

  # Keeps the tags on a thread right when Rails adds config.log_tags. Rails' executor
  # calls run and complete around each request and job.
  module RequestTags
    def self.run
      count_tags_once(::Rails.logger)
      tags = TaggedLogging.thread_tags
      [tags, tags.size]
    end

    # Removes the tags that the app added and did not remove, which would be
    # added to the next request too. On another thread the tags are not touched:
    # Rails completes the request again on its own thread, before the next one
    # starts there.
    def self.complete((tags, size))
      tags.slice!(size..) if tags.equal?(TaggedLogging.thread_tags)
    end

    # push_tags on a BroadcastLogger returns one result per logger, and Rails
    # takes their number for the number of tags to remove after the request.
    # Checked for each request, because an app can replace Rails.logger. One that
    # is frozen or already has its own push_tags is left as it is.
    def self.count_tags_once(logger)
      return unless ::ActiveSupport::BroadcastLogger === logger
      return if logger.frozen? || logger.singleton_class.method_defined?(:push_tags)

      logger.extend(TaggedLogging::LoggerGroup)
    end
    private_class_method :count_tags_once
  end

  class Railtie < ::Rails::Railtie
    config.logstash = ActiveSupport::OrderedOptions.new

    initializer :logstash_logger, before: :initialize_logger do |app|
      LogStashLogger.setup(app)
    end

    initializer :logstash_logger_tags do |app|
      app.executor.register_hook(RequestTags)
    end
  end
end
