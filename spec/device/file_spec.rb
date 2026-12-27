require 'logstash-logger'

describe LogStashLogger::Device::File do
  include_context 'device'

  it "writes to a file" do
    expect(file_device.to_io).to be_a ::File
  end

  describe "#reset" do
    it "reopens the file so later writes are kept" do
      file_device.write("before\n")
      file_device.reset
      file_device.write("after\n")
      file_device.flush

      expect(::File.read(file.path)).to eq("before\nafter\n")
    end

    it "reopens the file on the next write after close" do
      file_device.close
      file_device.write("after\n")
      file_device.flush

      expect(::File.read(file.path)).to eq("after\n")
    end
  end

  describe "sync" do
    let(:other_file) { Tempfile.new('other') }

    def file_sync(device)
      device.to_io.sync
    end

    it "is on by default, so a record is in the file right after the write" do
      file_device.write("test\n")

      expect(::File.read(file.path)).to eq("test\n")
    end

    it "stays on after a reset" do
      file_device.reset

      expect(file_sync(file_device)).to be(true)
    end

    it "is turned off by sync: false" do
      device = LogStashLogger::Device.new(type: :file, path: file.path, sync: false)

      expect(file_sync(device)).to be(false)
      device.reset
      expect(file_sync(device)).to be(false)
    end

    %i[multi_delegator balancer].each do |type|
      it "uses a top-level value of a #{type} instead of the default" do
        outputs = [{ type: :file, path: file.path }, { type: :file, path: other_file.path, sync: true }]
        device = LogStashLogger::Device.new(type: type, sync: false, outputs: outputs)

        expect(device.devices.map { |output| file_sync(output) }).to eq([false, true])
      end
    end

    it "uses a top-level value of a multi_logger instead of the default" do
      outputs = [{ type: :file, path: file.path }, { type: :file, path: other_file.path, sync: true }]
      logger = LogStashLogger.new(type: :multi_logger, sync: false, outputs: outputs)

      expect(logger.loggers.map { |child| file_sync(child.device) }).to eq([false, true])
    end
  end

  context "with shift options" do
    let(:shift_file) do
      temp = Tempfile.new('logstash_shift')
      temp.close
      temp
    end

    let(:shift_device) do
      LogStashLogger::Device.new(
        type: :file,
        path: shift_file.path,
        shift_age: 1,
        shift_size: 1
      )
    end

    let(:period_file) do
      temp = Tempfile.new('logstash_period_shift')
      temp.close
      temp
    end

    let(:period_device) do
      LogStashLogger::Device.new(
        type: :file,
        path: period_file.path,
        shift_age: 'daily',
        shift_period_suffix: '%Y-%m-%d'
      )
    end

    after do
      shift_device.close
      ::Dir.glob("#{shift_file.path}*").each do |path|
        ::File.delete(path) if ::File.exist?(path)
      end

      period_device.close
      ::Dir.glob("#{period_file.path}*").each do |path|
        ::File.delete(path) if ::File.exist?(path)
      end
    end

    it "wraps a Logger::LogDevice for rotation" do
      expect(shift_device.io).to be_a ::Logger::LogDevice
      expect(shift_device.to_io).to be_a ::File
    end

    it "rotates when shift_size is exceeded" do
      shift_device.write("a" * 10)
      shift_device.write("b" * 10)
      shift_device.close

      expect(::File.exist?("#{shift_file.path}.0")).to be(true)
    end

    describe "the start of a file" do
      let(:rotated_files) { ::Dir.glob("#{shift_file.path}*") }

      def device(**opts)
        LogStashLogger::Device.new(type: :file, path: shift_file.path, **opts)
      end

      # The file of a real app does not exist yet; an existing one got no header if it was not empty
      before { ::File.delete(shift_file.path) }

      { "size" => { shift_age: 3, shift_size: 50 }, "time" => { shift_age: 'daily' }, "suffix" => { shift_period_suffix: '%Y' } }.each do |name, opts|
        it "is the first record, with rotation by #{name}" do
          rotating = device(**opts)
          rotating.write("{\"n\":1}\n")

          expect(::File.read(shift_file.path)).to eq("{\"n\":1}\n")
          rotating.close
        end
      end

      it "is a record in every file after a rotation" do
        logger = LogStashLogger.new(type: :file, path: shift_file.path, shift_age: 3, shift_size: 200)
        4.times { |n| logger.info("record #{n}") }
        logger.close

        expect(rotated_files.size).to be > 1
        lines = rotated_files.flat_map { |path| ::File.readlines(path) }
        expect(lines).to all(start_with('{').and(end_with("}\n")))
      end

      # What is used with logger versions before 1.7.0
      it "is a record with a log device that has no skip_header option" do
        log_device = described_class::HeaderlessLogDevice.new(shift_file.path, shift_age: 3, shift_size: 5, binmode: true)
        2.times { log_device.write("{\"n\":1}\n") }
        log_device.close

        expect(rotated_files.map { |path| ::File.read(path) }).to eq(["{\"n\":1}\n"] * 2)
      end
    end

    it "reopens the rotating file on #reset" do
      period_device.write("before\n")
      period_device.reset
      period_device.write("after\n")
      period_device.close

      expect(::File.read(period_file.path)).to end_with("before\nafter\n")
    end

    describe "#flush" do
      let(:unsynced_device) do
        LogStashLogger::Device.new(type: :file, path: period_file.path, shift_age: 'daily', sync: false)
      end

      after { unsynced_device.close }

      it "writes out the records Ruby holds for the file" do
        unsynced_device.write("test\n")
        expect(::File.read(period_file.path)).not_to include("test")

        unsynced_device.flush
        expect(::File.read(period_file.path)).to end_with("test\n")
      end

      it "works after a reset" do
        unsynced_device.reset
        unsynced_device.write("test\n")
        unsynced_device.flush

        expect(::File.read(period_file.path)).to end_with("test\n")
      end

      it "does nothing after close" do
        unsynced_device.close

        expect { unsynced_device.flush }.not_to raise_error
      end

      it "flushes the new file after a rotation" do
        old_file = shift_device.to_io
        2.times { shift_device.write("a" * 10) }
        expect(shift_device.to_io).not_to be(old_file)

        expect(shift_device.to_io).to receive(:flush).and_call_original
        shift_device.flush
      end

      it "does nothing when a failed rotation left the file closed" do
        allow(::File).to receive(:rename).and_raise(Errno::EACCES)
        expect { 2.times { shift_device.write("a" * 10) } }.to output(/shifting failed|rotation|writing failed/).to_stderr
        expect(shift_device.to_io).to be_closed

        expect { shift_device.flush }.not_to raise_error
      end

      %i[multi_delegator balancer multi_logger].each do |type|
        it "works inside a #{type}" do
          error_io = StringIO.new
          logger = LogStashLogger.new(
            type: type, sync: false, error_logger: ::Logger.new(error_io),
            outputs: [{ type: :file, path: period_file.path, shift_age: 'daily' }]
          )
          logger.info("test")
          logger.flush

          expect(error_io.string).to be_empty
          expect(::File.read(period_file.path)).to include('"message":"test"')
          logger.close
        end
      end
    end

    it "uses shift_period_suffix for time-based rotation" do
      period_device.write("a")
      period_device.io.send(:shift_log_period, Time.new(2026, 1, 22))
      period_device.close

      expect(::File.exist?("#{period_file.path}.2026-01-22")).to be(true)
    end
  end

  context "when path is not specified" do
    it "raises an exception" do
      expect { described_class.new }.to raise_error(ArgumentError)
    end
  end
end
