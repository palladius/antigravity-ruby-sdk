# frozen_string_literal: true

# Tests for binary discovery — finding the localharness binary.
# These are UNIT tests (mock filesystem) — no harness needed.

RSpec.describe Antigravity::Connection::LocalConnection do
  describe '.find_binary!' do
    it 'discovers localharness from ANTIGRAVITY_HARNESS_PATH env var' do
      with_env('ANTIGRAVITY_HARNESS_PATH' => '/usr/local/bin/fake-harness') do
        allow(File).to receive(:executable?).with('/usr/local/bin/fake-harness').and_return(true)
        expect(described_class.find_binary!).to eq('/usr/local/bin/fake-harness')
      end
    end

    it 'discovers localharness from ~/.antigravity/bin' do
      harness_binary = File.expand_path('~/.antigravity/bin/localharness')
      with_env('ANTIGRAVITY_HARNESS_PATH' => nil) do
        allow(File).to receive(:executable?).and_return(false)
        allow(File).to receive(:executable?).with(harness_binary).and_return(true)
        expect(described_class.find_binary!).to include('localharness')
      end
    end

    it 'raises HarnessNotFoundError when binary is completely missing' do
      with_env('ANTIGRAVITY_HARNESS_PATH' => nil, 'ANTIGRAVITY_AUTO_DOWNLOAD' => 'false') do
        allow(File).to receive(:executable?).and_return(false)
        allow(described_class).to receive(:`).and_return('')  # which returns empty

        expect {
          described_class.find_binary!
        }.to raise_error(Antigravity::HarnessNotFoundError, /localharness/)
      end
    end
  end

  describe '#perform_handshake!' do
    it 'creates a secure temporary directory using Dir.mktmpdir' do
      connection = described_class.new(binary_path: '/fake/binary')
      mock_io = double('io', write: nil, flush: nil)
      connection.instance_variable_set(:@stdin, mock_io)
      connection.instance_variable_set(:@stdout, mock_io)

      allow(Antigravity::Protocol).to receive(:encode_input_config).and_return("config")
      allow(Antigravity::Protocol).to receive(:read_length_prefixed).and_return("frame")
      allow(Antigravity::Protocol).to receive(:decode_output_config).and_return({ port: 1234, api_key: "key" })
      allow(connection).to receive(:connect_websocket!).and_return(true)

      expect(Dir).to receive(:mktmpdir).with('antigravity-ruby-').and_return('/secure/tmp/dir')

      connection.send(:perform_handshake!)
    end
  end

  # Proto-audit drift #10: Python drains harness stderr in a daemon thread.
  # Without a drain, a chatty harness fills the ~64KB pipe and blocks forever.
  describe 'stderr drain' do
    it 'drains stderr continuously so the writer never blocks, keeping a bounded tail' do
      connection = described_class.new(binary_path: '/fake/binary')
      r, w = IO.pipe
      connection.instance_variable_set(:@stderr, r)
      connection.send(:start_stderr_reader!)

      writer = Thread.new do
        5_000.times { |i| w.puts("harness log line #{i} #{'x' * 80}") } # ~500KB >> pipe buffer
        w.close
      end

      expect(writer.join(5)).not_to be_nil, 'stderr writer blocked: pipe not drained'
      connection.send(:join_stderr_reader, 2)

      tail = connection.stderr_tail
      expect(tail).to include('harness log line 4999')
      expect(tail).not_to include('harness log line 0 ')
      expect(tail.lines.size).to be <= described_class::STDERR_TAIL_LINES
    ensure
      r&.close rescue nil
    end

    it 'includes the stderr tail in HarnessHandshakeError' do
      connection = described_class.new(binary_path: '/fake/binary')
      r, w = IO.pipe
      connection.instance_variable_set(:@stdin, double('stdin', write: nil, flush: nil, close: nil))
      connection.instance_variable_set(:@stdout, double('stdout', close: nil))
      connection.instance_variable_set(:@stderr, r)
      connection.send(:start_stderr_reader!)
      w.puts('FATAL: invalid InputConfig')
      w.close

      allow(Antigravity::Protocol).to receive(:read_length_prefixed)
        .and_raise(Antigravity::ProtocolError, 'EOF reading length prefix')

      expect { connection.send(:perform_handshake!) }
        .to raise_error(Antigravity::HarnessHandshakeError, /FATAL: invalid InputConfig/)
    end
  end

  # Proto-audit drift #15: the per-session storage tmpdir was never removed.
  describe 'storage tmpdir cleanup' do
    before do
      allow(Antigravity::Protocol).to receive(:encode_input_config).and_return('config')
      allow(Antigravity::Protocol).to receive(:read_length_prefixed).and_return('frame')
      allow(Antigravity::Protocol).to receive(:decode_output_config).and_return({ port: 1234, api_key: 'key' })
    end

    it 'removes the storage directory on disconnect!' do
      connection = described_class.new(binary_path: '/fake/binary')
      io = double('io', write: nil, flush: nil, close: nil)
      connection.instance_variable_set(:@stdin, io)
      connection.instance_variable_set(:@stdout, io)

      connection.send(:perform_handshake!)
      dir = connection.storage_directory
      expect(File.directory?(dir)).to be true

      connection.disconnect!
      expect(File.exist?(dir)).to be false
    end

    it 'removes the storage directory when the handshake fails' do
      connection = described_class.new(binary_path: '/fake/binary')
      io = double('io', write: nil, flush: nil, close: nil)
      connection.instance_variable_set(:@stdin, io)
      connection.instance_variable_set(:@stdout, io)
      allow(Antigravity::Protocol).to receive(:read_length_prefixed).and_raise(Antigravity::ProtocolError, 'EOF')

      created = nil
      allow(Dir).to receive(:mktmpdir).and_wrap_original { |m, *a| created = m.call(*a) }

      expect { connection.send(:perform_handshake!) }.to raise_error(Antigravity::HarnessHandshakeError)
      expect(created).not_to be_nil
      expect(File.exist?(created)).to be false
    end
  end

  # Helper to temporarily override ENV
  def with_env(overrides, &block)
    old_values = {}
    overrides.each do |key, val|
      old_values[key] = ENV[key]
      if val.nil?
        ENV.delete(key)
      else
        ENV[key] = val
      end
    end
    yield
  ensure
    old_values.each { |key, val| val.nil? ? ENV.delete(key) : ENV[key] = val }
  end
end
