require 'logstash-logger'
require 'io/wait'
require 'json'
require 'stringio'
require 'timeout'
require 'tmpdir'

# Threads that use a file output while another one closes or replaces its file
describe LogStashLogger::Device::File, 'used by several threads' do
  let(:dir) { Dir.mktmpdir }
  let(:path) { File.join(dir, 'app.log') }
  let(:error_log) { StringIO.new }
  let(:entered) { Queue.new }
  let(:resume) { Queue.new }

  after { FileUtils.remove_entry(dir) }

  def options(**opts)
    { type: :file, path: path, error_logger: ::Logger.new(error_log) }.merge(opts)
  end

  # The file output itself, also inside another output
  def file_output(logger)
    logger = logger.loggers.first if logger.is_a?(LogStashLogger::MultiLogger)
    device = logger.device
    device.respond_to?(:devices) ? device.devices.first : device
  end

  # Makes the first call of the method wait just before the real one runs
  def pause(object, method)
    entered, resume = self.entered, self.resume
    calls = 0
    object.define_singleton_method(method) do |*args, **opts, &block|
      if (calls += 1) == 1
        entered << true
        resume.pop
      end
      opts.empty? ? super(*args, &block) : super(*args, **opts, &block)
    end
  end

  def wait_until_paused
    expect(entered.pop(timeout: 10)).to be(true), 'the paused method was not called'
  end

  # Whether the thread is waiting for a lock that another thread holds
  def waiting_for_lock?(thread)
    thread.stop? && thread.backtrace&.first.to_s.include?('synchronize')
  end

  # Runs +other+ at the point where +first+ is paused: until it is done or, if
  # the two exclude each other, until it waits for its turn
  def interleave(first, other)
    threads = [Thread.new(&first)]
    wait_until_paused
    threads << Thread.new(&other)
    threads.each { |thread| thread.report_on_exception = false }
    Timeout.timeout(10) { sleep 0.001 until !threads.last.alive? || waiting_for_lock?(threads.last) }
    resume << true
    threads.each { |thread| expect(thread.join(10)).to be_truthy, 'deadlock' }
  end

  def messages
    File.readlines(path).grep(/\A{/).map { |line| JSON.parse(line)['message'] }
  end

  { 'a file' => {}, 'a rotating file' => { shift_age: 5 } }.each do |name, rotation|
    describe name do
      %i[reopen reset close].each do |change|
        it "can be flushed during #{change}" do
          logger = LogStashLogger.new(options(sync: false, **rotation))
          logger.info('before')
          pause(logger.device.to_io, :flush)

          interleave(-> { logger.flush }, -> { logger.public_send(change) })
          expect(messages).to eq(['before'])
        end

        it "loses no record that is written during #{change}" do
          logger = LogStashLogger.new(options(**rotation))
          pause(logger.device.io, :write)

          expect { interleave(-> { logger.info('during') }, -> { logger.public_send(change) }) }.not_to output.to_stderr
          expect(messages).to eq(['during'])
        end
      end

      it 'is opened once if two threads write after close' do
        device = LogStashLogger::Device.new(options(**rotation))
        device.close
        pause(device, :open)
        opened = []
        real_open = device.method(:open)
        device.define_singleton_method(:open) { real_open.call.tap { opened << io } }

        interleave(-> { device.write("1\n") }, -> { device.write("2\n") })
        expect(opened.size).to eq(1)
        expect(File.readlines(path).grep_v(/\A#/)).to match_array(%W[1\n 2\n])
      end

      it 'works in a process that was forked while another thread was writing' do
        skip 'needs fork' unless Process.respond_to?(:fork)
        logger = LogStashLogger.new(options(**rotation))
        pause(logger.device.io, :write)
        writer = Thread.new { logger.info('parent') }
        wait_until_paused
        reader, status = IO.pipe
        pid = fork do
          logger.info('child')
          logger.flush
          logger.reopen
          logger.info('child, reopened')
          status << 'done'
        ensure
          exit!
        end
        status.close
        finished = reader.wait_readable(10) && reader.read
        resume << true
        writer.join(10)

        expect(finished).to eq('done')
        expect(messages).to eq(['child', 'child, reopened', 'parent'])
      ensure
        if pid
          Process.kill(:KILL, pid) unless finished
          Process.wait(pid)
        end
      end
    end
  end

  %i[multi_delegator balancer multi_logger].each do |type|
    %i[reopen reset close].each do |change|
      it "can be flushed during #{change} inside a #{type}" do
        logger = LogStashLogger.new(type: type, error_logger: ::Logger.new(error_log), outputs: [options(sync: false)])
        logger.info('before')
        pause(file_output(logger).io, :flush)

        interleave(-> { logger.flush }, -> { logger.public_send(change) })
        expect(error_log.string).to be_empty
        expect(messages).to eq(['before'])
      end
    end
  end

  it 'does not hold its lock while it reports an error' do
    logger = LogStashLogger.new(options)
    logger.device.error_logger = logger # so a report needs the lock of the logger
    allow(logger.device).to receive(:open).and_wrap_original do |original|
      raise Errno::EACCES if Thread.current[:failing]
      original.call
    end
    pause(logger, :error)
    failing = -> { Thread.current[:failing] = true; logger.device.reset }

    expect { interleave(failing, -> { logger.info('other') }) }.to output(/Permission denied|\A\z/).to_stderr
    expect(messages).to include('other')
  end

  describe 'in a signal handler' do
    # Runs the block in a real handler, for the signal that logrotate setups use
    def in_signal_handler(&block)
      done = Queue.new
      previous = trap(:HUP) { done << (begin; block.call; rescue StandardError => e; e; end) }
      Process.kill(:HUP, Process.pid)
      done.pop(timeout: 10)
    ensure
      trap(:HUP, previous || 'DEFAULT')
    end

    it 'can be reopened by a thread that the handler starts, as the docs say' do
      logger = LogStashLogger.new(options)
      File.rename(path, "#{path}.1")
      in_signal_handler { Thread.new { logger.reopen } }.join(10)
      logger.info('after')

      expect(messages).to eq(['after'])
    end

    %i[close reset flush].each do |method|
      it "still does #{method}, which needs no other lock" do
        device = LogStashLogger::Device.new(options(sync: false))
        file = device.io
        device.write("record\n")
        result = in_signal_handler { device.public_send(method) }

        expect(result).not_to be_a(StandardError)
        expect(error_log.string).to be_empty
        expect(file.closed?).to be(method != :flush)
        expect(File.read(path)).to eq("record\n")
      end
    end
  end
end
