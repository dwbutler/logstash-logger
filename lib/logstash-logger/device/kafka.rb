module LogStashLogger
  module Device
    class Kafka < Connectable
      class TLSConfiguration
        attr_reader :ssl_ca_cert, :ssl_client_cert, :ssl_client_cert_key

        def initialize(opts = {})
          @ssl_ca_cert = opts[:ssl_ca_cert]
          @ssl_client_cert = opts[:ssl_client_cert]
          @ssl_client_cert_key = opts[:ssl_client_cert_key]
        end

        def cert_bundle
          @cert_bundle ||= all_cert_params? ? cert_params_as_hash : {}
        end

        def valid?
          all_cert_params? || no_cert_params?
        end

        def invalid?
          !valid?
        end

        private

        def cert_params_as_hash
          { ssl_ca_cert: @ssl_ca_cert,
            ssl_client_cert: @ssl_client_cert,
            ssl_client_cert_key: @ssl_client_cert_key,
          }
        end

        def all_cert_params?
          cert_params_as_hash.values.compact.length == valid_cert_params_length
        end

        def no_cert_params?
          cert_params_as_hash.values.compact.empty?
        end

        def valid_cert_params_length
          cert_params_as_hash.keys.length
        end
      end

      attr_reader :topic, :brokers, :cert_bundle, :kafka_tls_configurator,
        :client_id

      # Errors that will recur on every retry of the same records. Looked up by
      # name at rescue time, because ruby-kafka is only required in #initialize.
      NOT_RETRYABLE_ERRORS = %w[MessageSizeTooLarge RecordListTooLarge BufferOverflow].freeze

      def initialize(opts = {}, kafka_tls_configurator = TLSConfiguration)
        require 'ruby-kafka'
        super(opts)

        opts = normalize_uri_options(opts)
        @client_id = opts[:client_id]
        @topic = normalize_topic(opts[:topic])
        @buffer_group = @topic
        @kafka_tls_configurator = kafka_tls_configurator
        @brokers = make_brokers_array(opts[:brokers])
        raise_no_brokers_set! if @brokers.empty?
        make_cert_bundle(opts)
      end

      def connection
        forget_connection_after_fork
        @io ||= ::Kafka.new(**kafka_client_connection_hash)
      end

      def connect
        @io = connection
      end

      def write_one(message, topic=nil)
        topic ||= @topic
        write_messages_to_broker_and_deliver do |producer|
          producer.produce(message, topic: topic)
        end
      end

      def write_batch(messages, topic=nil)
        topic ||= @topic
        write_messages_to_broker_and_deliver do |producer|
          messages.each {|msg| producer.produce(msg, topic: topic) }
        end
      rescue => e
        raise if retryable_error?(e)
        deliver_one_at_a_time(messages, topic)
      end

      # Leaves out the TLS options and the client
      def inspect
        "#<#{self.class} topic=#{@topic.inspect}>"
      end

      private

      # One record the broker or client will never accept fails the whole batch.
      # Send the records one at a time and drop only the ones that are still
      # rejected. Retryable errors raise, so the buffer retries the batch.
      def deliver_one_at_a_time(messages, topic)
        messages.each do |message|
          begin
            write_one(message, topic)
          rescue => e
            raise if retryable_error?(e)
            log_warning("dropping a record of #{message.to_s.bytesize} bytes that Kafka rejected: #{e.class}")
          end
        end
      end

      def retryable_error?(error)
        NOT_RETRYABLE_ERRORS.none? do |name|
          ::Kafka.const_defined?(name) && error.is_a?(::Kafka.const_get(name))
        end
      end

      def write_messages_to_broker_and_deliver(&block)
        with_connection do
          kproducer = producer
          block.call(kproducer) if block_given?
          kproducer.deliver_messages
        end
      end

      def close!
        begin
          if @producer
            if @producer.respond_to?(:shutdown)
              @producer.shutdown
            elsif @producer.respond_to?(:close)
              @producer.close
            end
          end
        ensure
          @producer = nil
          super
        end
      end

      # Overrides Connectable's. Called by forget_connection_after_fork the
      # first time a forked process uses the connection.
      #
      # The client and its producer hold the parent's broker connections, and
      # sharing them would mix the two processes' requests and responses. Drop
      # both without shutting them down, so this process builds its own.
      def release_inherited_connection(_client)
        @producer = nil
      end

      def kafka_client_connection_hash
        { seed_brokers: @brokers,
          client_id: @client_id,
        }.merge(@cert_bundle)
      end

      def producer
        @producer ||= (connected? ? @io : connection).producer
      end

      def raise_no_topic_set!
        fail ArgumentError, "a topic must be configured"
      end

      def raise_no_brokers_set!
        fail ArgumentError, "brokers must be configured"
      end

      def normalize_topic(topic)
        normalized = topic.to_s.strip
        return raise_no_topic_set! if normalized.empty?
        normalized
      end

      def make_brokers_array(opt)
        brokers =
          case opt
          when Array
            opt.flatten
          when String
            opt.split(/\s+/)
          else
            []
          end
        brokers.compact.map(&:to_s).reject(&:empty?)
      end

      def normalize_uri_options(opts)
        normalized = opts.dup
        if normalized[:brokers].nil?
          if normalized[:hosts]
            normalized[:brokers] = normalized[:hosts]
          elsif normalized[:host]
            broker = bracket_ipv6(normalized[:host])
            broker = "#{broker}:#{normalized[:port]}" if normalized[:port]
            normalized[:brokers] = broker
          end
        end
        if normalized[:topic].nil? && normalized[:path]
          normalized[:topic] = normalized[:path].to_s.sub(%r{\A/}, '')
        end
        normalized
      end

      # The client parses a broker as a URI, where an IPv6 address needs brackets
      def bracket_ipv6(host)
        host.to_s.match?(/\A[\h.]*:[\h.]*:[\h.:]*\z/) ? "[#{host}]" : host
      end

      def make_cert_bundle(opts)
        tls_conf = kafka_tls_configurator.new(opts)
        if tls_conf.invalid?
          fail ArgumentError, "all ssl parameters (ssl_ca_cert, ssl_client_cert and ssl_client_cert_key) are required or do use any of them to not use TLS"
        end
        @cert_bundle ||= tls_conf.cert_bundle
      end
    end
  end
end
