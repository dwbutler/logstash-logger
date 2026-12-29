require 'logstash-logger/device/base'

module LogStashLogger
  module Device
    DEFAULT_TYPE = :udp

    # A rediss:// URI is a Redis output with ssl_enable. No other option may
    # change that, so these replace the ones from the query.
    REDISS_OPTIONS = {type: 'redis', ssl_enable: true, ssl: nil, url: nil}.freeze

    # The query of an http:// or https:// URI can set these options. Any other
    # parameter, even one named like another option, belongs to the collector.
    HTTP_QUERY_OPTIONS = %i[
      sync buffer_max_items buffer_max_interval buffer_flush_at_exit
      drop_messages_on_flush_error drop_messages_on_full_buffer
      final_flush_timeout max_record_bytes format content_type
      connect_timeout write_timeout read_timeout
    ].freeze

    autoload :Base, 'logstash-logger/device/base'
    autoload :Connectable, 'logstash-logger/device/connectable'
    autoload :Socket, 'logstash-logger/device/socket'
    autoload :WriteDeadline, 'logstash-logger/device/write_deadline'
    autoload :UDP, 'logstash-logger/device/udp'
    autoload :TCP, 'logstash-logger/device/tcp'
    autoload :Unix, 'logstash-logger/device/unix'
    autoload :Redis, 'logstash-logger/device/redis'
    autoload :Kafka, 'logstash-logger/device/kafka'
    autoload :Kinesis, 'logstash-logger/device/kinesis'
    autoload :Firehose, 'logstash-logger/device/firehose'
    autoload :File, 'logstash-logger/device/file'
    autoload :IO, 'logstash-logger/device/io'
    autoload :Stdout, 'logstash-logger/device/stdout'
    autoload :Stderr, 'logstash-logger/device/stderr'
    autoload :Balancer, 'logstash-logger/device/balancer'
    autoload :MultiDelegator, 'logstash-logger/device/multi_delegator'
    autoload :HTTP, 'logstash-logger/device/http'

    def self.new(opts)
      opts = opts.dup
      build_device(opts)
    end

    def self.build_device(opts)
      if (parsed_uri_opts = parse_uri_config(opts))
        opts.delete(:uri)
        opts.merge!(parsed_uri_opts)
      end

      type = opts.delete(:type) || DEFAULT_TYPE

      device_klass_for(type).new(opts)
    end

    def self.parse_uri_config(opts)
      if (uri = opts[:uri])
        require 'uri'
        parsed = parse_uri(uri)
        return parse_http_uri(parsed) if %w[http https].include?(parsed.scheme)

        # hostname is the host without the brackets around an IPv6 address
        options = {type: parsed.scheme, host: parsed.hostname, port: parsed.port, path: parsed.path}
          .merge(parse_uri_query(parsed.query))
        options.merge!(REDISS_OPTIONS) if parsed.scheme == 'rediss'
        options[:type] == 'redis' ? parse_uri_credentials(parsed).merge(options) : options
      end
    end

    # The HTTP output takes a URL, so the URI becomes that, without the options
    # in its query. The other parameters are kept exactly as they were written.
    def self.parse_http_uri(parsed)
      options, rest = parsed.query.to_s.split('&', -1).partition do |parameter|
        parse_uri_query(parameter).keys.any? { |key| HTTP_QUERY_OPTIONS.include?(key) }
      end
      parsed.query = (rest.join('&') unless rest.empty?) if options.any?

      parse_uri_query(options.join('&')).merge(type: 'http', url: parsed)
    end

    # The original error repeats the URI, which can contain a password
    def self.parse_uri(uri)
      ::URI.parse(uri)
    rescue ::URI::InvalidURIError
      raise ::URI::InvalidURIError,
        "uri is not a valid URI. Special characters in it must be percent-encoded.", cause: nil
    end

    # An empty user or password counts as not set: the client would send an
    # empty user to the server instead of using the default one.
    def self.parse_uri_credentials(parsed)
      {username: parsed.user, password: parsed.password}
        .reject { |_, value| value.nil? || value.empty? }
        .transform_values { |value| ::URI.decode_uri_component(value) }
    end

    def self.parse_uri_query(query)
      return {} unless query && !query.empty?
      ::URI.decode_www_form(query).each_with_object({}) do |(key, value), acc|
        next unless key
        key = key.to_s.strip
        next if key.empty?
        acc[key.to_sym] = value
      end
    end

    def self.device_klass_for(type)
      case type.to_sym
        when :udp then UDP
        when :tcp then TCP
        when :unix then Unix
        when :file then File
        when :redis then Redis
        when :kafka then Kafka
        when :kinesis then Kinesis
        when :firehose then Firehose
        when :io then IO
        when :stdout then Stdout
        when :stderr then Stderr
        when :multi_delegator then MultiDelegator
        when :balancer then Balancer
        when :http then HTTP
        else fail ArgumentError, 'Invalid device type'
      end
    end
  end
end
