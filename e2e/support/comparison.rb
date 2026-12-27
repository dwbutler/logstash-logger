require 'digest'

module E2E
  # Compares what a collector received with what the app logged.
  class Comparison
    attr_reader :missing, :repeated, :damaged, :shared_connections

    # +may_miss+ and +may_repeat+ are ids that the docs allow to be lost or sent
    # twice in this scenario. +may_cut_off+ allows the last record of a
    # connection to be incomplete.
    def initialize(logged, received, may_miss: [], may_repeat: [], may_cut_off: false)
      @logged = logged.to_h { |record| [record.id, record] }
      # Rails logs lines of its own, which only have to be intact
      copies = received.select(&:id).group_by(&:id)

      @missing = @logged.values_at(*(@logged.keys - copies.keys - may_miss))
      @repeated = copies.except(*may_repeat).select { |_, records| records.size > 1 }
      @damaged = received.filter_map { |record| (problem = damage(record)) && [problem, record] }
      @damaged.reject! { |_, record| cut_off?(record, received) } if may_cut_off
      @shared_connections = copies.values.flatten.select(&:connection)
        .group_by(&:connection).transform_values { |records| records.map { |r| r.event['pid'] }.uniq }
        .select { |_, pids| pids.size > 1 }
    end

    def ok?
      [missing, repeated, damaged, shared_connections].all?(&:empty?)
    end

    def to_s
      [
        section('missing', missing) { |record| "#{record.id} logged by #{record.pid}" },
        section('repeated', repeated) do |id, records|
          "#{id} logged by #{@logged[id]&.pid}, #{records.size} times: #{records.map { |r| r.connection || '?' }.join(', ')}"
        end,
        section('damaged', damaged) { |problem, record| "#{problem}, #{record.connection}: #{record.raw[0, 300].inspect}" },
        section('connections used by several processes', shared_connections) { |name, pids| "#{name}: #{pids.join(', ')}" }
      ].compact.join("\n")
    end

    private

    def damage(record)
      return "not a complete JSON record (#{record.raw.bytesize} bytes)" unless record.event
      return unless record.id
      logged = @logged[record.id] or return 'never logged'
      'content changed' unless Digest::SHA256.hexdigest(record.event['payload'].to_s) == logged.digest &&
        record.event['pid'] == logged.pid
    end

    def cut_off?(record, received)
      record.event.nil? && !record.raw.end_with?("\n") &&
        received.reverse_each.find { |other| other.connection == record.connection }.equal?(record)
    end

    def section(title, items, limit: 10, &line)
      return if items.empty?
      lines = items.first(limit).map { |item| "    #{line.call(item)}" }
      lines << "    ... and #{items.size - limit} more" if items.size > limit
      "  #{items.size} #{title}:\n#{lines.join("\n")}"
    end
  end
end
