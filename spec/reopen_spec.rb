require 'logstash-logger'
require 'socket'
require 'stringio'
require 'tmpdir'

describe LogStashLogger, "#reopen" do
  let(:dir) { Dir.mktmpdir }
  let(:path) { File.join(dir, "app.log") }
  let(:other_path) { File.join(dir, "other.log") }
  let(:file) { { type: :file, path: path } }
  let(:other_file) { { type: :file, path: other_path } }

  after { FileUtils.remove_entry(dir) }

  # Moves the files away as logrotate does, then reopens
  def rotate(logger, *paths)
    paths.each { |name| File.rename(name, "#{name}.1") }
    logger.reopen
  end

  def messages(name)
    File.readlines(name).grep(/\A{/).map { |line| JSON.parse(line)["message"] }
  end

  {
    "a file" => {},
    "a rotating file" => { shift_age: 5 },
    "a file with sync: false" => { sync: false }
  }.each do |name, options|
    it "writes to the path again after #{name} was moved" do
      logger = described_class.new(**file, **options)
      logger.info("before")
      expect(rotate(logger, path)).to equal(logger)
      logger.info("after")
      logger.close

      expect(messages("#{path}.1")).to eq(["before"])
      expect(messages(path)).to eq(["after"])
    end
  end

  %i[multi_logger multi_delegator balancer].each do |type|
    it "reopens every file of a #{type}" do
      logger = described_class.new(type: type, outputs: [file, other_file])
      expect(rotate(logger, path, other_path)).to equal(logger)
      20.times { logger.info("after") }

      expect([path, other_path].map { |name| File.exist?(name) }).to eq([true, true])
      expect(messages(path) + messages(other_path)).to eq(["after"] * (type == :balancer ? 20 : 40))
      expect([path, other_path].sum { |name| File.size("#{name}.1") }).to eq(0)
    end
  end

  it "reopens the other loggers of a multi_logger" do
    logger = LogStashLogger::MultiLogger.new([::Logger.new(path), Object.new, described_class.new(other_file)])
    rotate(logger, path, other_path)

    expect([path, other_path].map { |name| File.exist?(name) }).to eq([true, true])
  end

  it "loses no records of threads that are logging" do
    logger = described_class.new(file)
    threads = Array.new(4) { |t| Thread.new { 300.times { |i| logger.info("#{t}-#{i}") } } }
    renamed = Array.new(20) do |i|
      File.rename(path, "#{path}.#{i}")
      logger.reopen
      "#{path}.#{i}"
    end
    threads.each(&:join)

    expect([*renamed, path].flat_map { |name| messages(name) }.uniq.size).to eq(1200)
  end

  it "keeps an IO open and the records in the buffer of a network output" do
    io = StringIO.new
    server = TCPServer.new("127.0.0.1", 0)
    tcp = { type: :tcp, host: "127.0.0.1", port: server.addr[1], buffer_max_interval: 60 }
    logger = described_class.new(type: :multi_delegator, outputs: [{ type: :io, io: io }, tcp])
    logger.info("buffered")
    logger.reopen
    logger.info("after")
    logger.flush(force: true)

    client = server.accept
    expect(Array.new(2) { JSON.parse(client.gets)["message"] }).to eq(%w[buffered after])
    expect(io.string.lines.size).to eq(2)
  ensure
    [client, server].compact.each(&:close)
  end

  it "does nothing on a syslog logger" do
    # The name is the one in syslog_spec.rb: the first logger sets it for the whole process
    logger = described_class.new(type: :syslog, program_name: 'MyApp')

    expect(logger.reopen).to equal(logger)
  end

  describe "with an argument" do
    it "switches to that file and reopens it from then on, as Ruby's Logger does" do
      logger = described_class.new(file)
      logger.info("first")
      logger.reopen(other_path)
      logger.info("second")
      rotate(logger, path, other_path)
      logger.info("third")

      expect(messages("#{path}.1")).to eq(["first"])
      expect(messages("#{other_path}.1")).to eq(["second"])
      expect(messages(other_path)).to eq(["third"])
      expect(File.exist?(path)).to be(false)
    end

    it "accepts the rotation options" do
      logger = described_class.new(file)
      logger.reopen(other_path, 5, 10)
      2.times { logger.info("message") }

      expect(File.exist?("#{other_path}.0")).to be(true)
    end

    it "switches to an IO" do
      io = StringIO.new
      logger = described_class.new(file)
      logger.reopen(io)
      logger.info("message")
      logger.reopen
      logger.info("message")

      expect(io.string.lines.size).to eq(2)
      expect(File.size(path)).to eq(0)
    end
  end
end
