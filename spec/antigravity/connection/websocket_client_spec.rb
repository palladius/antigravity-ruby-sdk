# frozen_string_literal: true

require 'socket'
require 'websocket'

# UNIT tests for the WebSocket client against an in-process fake WS server
# (no localharness needed). Proto-audit drifts #9 and #16.
RSpec.describe Antigravity::Connection::WebSocketClient do
  # Minimal WebSocket server: accepts ONE client, completes the handshake,
  # records the request headers, then runs the given block with the socket.
  class FakeWsServer
    attr_reader :port, :headers

    def initialize(port: 0, delay: 0, &on_client)
      @server = nil
      @port = port
      @delay = delay
      @on_client = on_client
      @headers = nil
      @ready = Queue.new
      @release = Queue.new
    end

    def start
      if @delay.positive?
        @thread = Thread.new do
          sleep @delay
          listen_and_serve
        end
      else
        @server = TCPServer.new('127.0.0.1', @port)
        @port = @server.addr[1]
        @thread = Thread.new { serve }
      end
      self
    end

    def release!
      @release << true
    end

    def stop
      release!
      @thread&.join(2)
      @server&.close rescue nil
    end

    private

    def listen_and_serve
      @server = TCPServer.new('127.0.0.1', @port)
      serve
    end

    def serve
      sock = @server.accept
      hs = WebSocket::Handshake::Server.new
      hs << sock.readpartial(4096) until hs.finished?
      @headers = hs.headers
      sock.write(hs.to_s)
      @on_client&.call(sock, hs.version)
      @release.pop
      sock.close rescue nil
    rescue IOError, Errno::ECONNRESET
      nil
    end
  end

  def free_port
    s = TCPServer.new('127.0.0.1', 0)
    port = s.addr[1]
    s.close
    port
  end

  def text_frame(data, version)
    WebSocket::Frame::Outgoing::Server.new(version: version, data: data, type: :text).to_s
  end

  describe '#receive_json (drift #9: buffered frames)' do
    it 'returns every frame delivered in a single TCP write without waiting for more socket data' do
      server = FakeWsServer.new do |sock, version|
        # Three frames in ONE write → arrive in one read_nonblock chunk.
        sock.write(text_frame('{"a":1}', version) + text_frame('{"b":2}', version) + text_frame('{"c":3}', version))
      end.start

      client = described_class.new(port: server.port, api_key: 'k')
      client.connect!

      t0 = Process.clock_gettime(Process::CLOCK_MONOTONIC)
      msgs = Array.new(3) { client.receive_json(timeout: 2) }
      elapsed = Process.clock_gettime(Process::CLOCK_MONOTONIC) - t0

      expect(msgs).to eq([{ a: 1 }, { b: 2 }, { c: 3 }])
      expect(elapsed).to be < 1.0
    ensure
      client&.close
      server&.stop
    end

    it 'still honours idle_timeout when nothing is buffered' do
      server = FakeWsServer.new.start
      client = described_class.new(port: server.port, api_key: 'k')
      client.connect!

      expect(client.receive_json(timeout: 2, idle_timeout: 0.1)).to be_nil
    ensure
      client&.close
      server&.stop
    end
  end

  describe '#connect! (drift #16: retry/backoff + header)' do
    it 'sends the x-goog-api-key header from OutputConfig' do
      server = FakeWsServer.new.start
      client = described_class.new(port: server.port, api_key: 'sekret-123')
      client.connect!

      expect(server.headers['x-goog-api-key']).to eq('sekret-123')
    ensure
      client&.close
      server&.stop
    end

    it 'retries with backoff until the harness starts listening' do
      port = free_port
      server = FakeWsServer.new(port: port, delay: 0.3).start

      client = described_class.new(port: port, api_key: 'k')
      expect { client.connect!(retries: 8, backoff: 0.05) }.not_to raise_error
      expect(client).to be_connected
    ensure
      client&.close
      server&.stop
    end

    it 'raises ProtocolError after exhausting retries' do
      port = free_port
      client = described_class.new(port: port, api_key: 'k')

      expect { client.connect!(retries: 2, backoff: 0.01) }
        .to raise_error(Antigravity::ProtocolError, /#{port}.*2 attempts/)
    end

    it 'tries localhost first, then falls back to 127.0.0.1 (like the Python SDK)' do
      expect(described_class::HOSTS).to eq(%w[localhost 127.0.0.1])
    end
  end
end
