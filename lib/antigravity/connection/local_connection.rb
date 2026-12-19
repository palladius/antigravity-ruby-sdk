# frozen_string_literal: true

require 'open3'
require 'fileutils'
require 'tmpdir'

module Antigravity
  module Connection
    # Manages the full lifecycle of communicating with the localharness Go binary.
    #
    # Lifecycle: discover → spawn → stdio handshake → WebSocket → events → shutdown
    #
    # The localharness binary is the core Go engine that powers Antigravity.
    # It handles model calls, tool orchestration, and agent logic.
    # This class is the Ruby adapter that speaks its protocol.
    class LocalConnection < Base
      # Known locations for the localharness binary (checked in order).
      # IMPORTANT: The standalone `localharness` binary (from PyPI wheel) uses
      # the stdin/stdout protobuf handshake. The `language_server` binary
      # (Antigravity.app) does NOT — it's the IDE server mode.
      BINARY_SEARCH_PATHS = [
        File.expand_path('~/.antigravity/bin/localharness'),
        File.expand_path('~/.local/bin/localharness'),
      ].freeze

      HARNESS_SUBCOMMAND = 'localharness'

      # Max harness stderr lines kept in memory for diagnostics (ring buffer).
      STDERR_TAIL_LINES = 200

      attr_reader :port, :api_key, :pid, :storage_directory

      def initialize(binary_path: nil)
        @binary_path = binary_path || self.class.find_binary!
        @port = nil
        @api_key = nil
        @pid = nil
        @stdin = nil
        @stdout = nil
        @stderr = nil
        @connected = false
        @storage_directory = nil
        @stderr_lines = []
        @stderr_mutex = Mutex.new
        @stderr_thread = nil
      end

      # Last lines the harness wrote to stderr (newline-joined), for error messages.
      def stderr_tail
        @stderr_mutex.synchronize { @stderr_lines.join("\n") }
      end

      # --- Binary Discovery ---

      # Finds the localharness binary. Search order:
      #   1. ANTIGRAVITY_HARNESS_PATH env var
      #   2. Antigravity.app (macOS)
      #   3. ~/.antigravity/bin/
      #   4. PATH lookup via `which`
      #   5. Auto-download from PyPI (unless ANTIGRAVITY_AUTO_DOWNLOAD=false)
      #
      # @return [String] absolute path to the binary
      # @raise [HarnessNotFoundError] if not found anywhere
      def self.find_binary!
        # 1. Env var override
        if (env_path = ENV['ANTIGRAVITY_HARNESS_PATH'])
          return env_path if File.executable?(env_path)

          raise HarnessNotFoundError,
            "ANTIGRAVITY_HARNESS_PATH=#{env_path} is not executable"
        end

        # 2. Known paths
        BINARY_SEARCH_PATHS.each do |path|
          return path if File.executable?(path)
        end

        # 3. PATH lookup
        which_result = `which localharness 2>/dev/null`.strip
        return which_result unless which_result.empty?

        # 4. Auto-download from PyPI wheel (opt-out with ANTIGRAVITY_AUTO_DOWNLOAD=false)
        auto_dl = ENV.fetch('ANTIGRAVITY_AUTO_DOWNLOAD', 'true').downcase
        unless %w[false 0 no].include?(auto_dl)
          $stderr.puts "⏳ localharness not found locally. Downloading from PyPI... this may take a minute."
          return BinaryFetcher.fetch!
        end

        raise HarnessNotFoundError,
          "Could not find localharness binary. Install Antigravity.app, set ANTIGRAVITY_HARNESS_PATH, or allow auto-download."
      end

      # --- Connection Lifecycle ---

      def connect!
        spawn_process!
        perform_handshake!
        connect_websocket!
        @connected = true
        self
      end

      def connected?
        @connected && process_alive? && @ws_client&.connected?
      end

      def disconnect!
        @connected = false
        @ws_client&.close
        kill_process!
      end

      # Expose the WebSocket client for Conversation to use
      def ws_client
        @ws_client
      end

      private

      def spawn_process!
        # Only pass 'localharness' subcommand when binary is language_server
        # (Antigravity.app). The standalone localharness binary needs no subcommand.
        cmd = if @binary_path.end_with?('language_server')
                [@binary_path, HARNESS_SUBCOMMAND]
              else
                [@binary_path]
              end

        @stdin, @stdout, @stderr, @wait_thread = Open3.popen3(*cmd)
        @pid = @wait_thread.pid
        start_stderr_reader!
      rescue Errno::ENOENT => e
        raise HarnessNotFoundError, "Failed to spawn localharness: #{e.message}"
      end

      # Proto-audit drift #10: like the Python SDK, drain harness stderr in a
      # background thread. Otherwise a chatty harness fills the ~64KB pipe buffer
      # and blocks forever. The last STDERR_TAIL_LINES lines are kept for errors.
      def start_stderr_reader!
        return unless @stderr

        io = @stderr
        @stderr_thread = Thread.new do
          Thread.current.report_on_exception = false
          Thread.current.name = 'localharness-stderr'
          io.each_line do |line|
            @stderr_mutex.synchronize do
              @stderr_lines << line.scrub.chomp
              @stderr_lines.shift while @stderr_lines.size > STDERR_TAIL_LINES
            end
          end
        rescue IOError, SystemCallError
          nil # stream closed
        end
      end

      def join_stderr_reader(timeout)
        @stderr_thread&.join(timeout)
      end

      def stderr_detail
        tail = stderr_tail.strip
        tail.empty? ? '' : " Stderr: #{tail}"
      end

      def perform_handshake!
        @storage_directory = Dir.mktmpdir('antigravity-ruby-')

        # Send InputConfig via stdin
        input_config = Protocol.encode_input_config(
          storage_directory: @storage_directory,
          bind_address: 'localhost'
        )
        @stdin.write(input_config)
        @stdin.flush

        # Read OutputConfig from stdout
        frame = Protocol.read_length_prefixed(@stdout, timeout: Antigravity.config.timeout_handshake)
        output = Protocol.decode_output_config(frame)
        @port = output[:port]
        @api_key = output[:api_key]

        raise ProtocolError, 'Harness returned port=0' if @port.to_i.zero?
      rescue IOError, SystemCallError, ProtocolError => e
        kill_process!
        raise HarnessHandshakeError, "Stdio handshake failed: #{e.message}#{stderr_detail}"
      end

      def connect_websocket!
        @ws_client = WebSocketClient.new(port: @port, api_key: @api_key)
        @ws_client.connect!
      rescue => e
        kill_process!
        raise ProtocolError, "WebSocket connection failed: #{e.message}#{stderr_detail}"
      end

      def process_alive?
        return false unless @pid

        Process.kill(0, @pid)
        true
      rescue Errno::ESRCH, Errno::EPERM
        false
      end

      # Teardown order mirrors the Python SDK: close stdin (the Go main loop exits on
      # EOF), wait, escalate TERM -> KILL, then let the stderr reader hit EOF so the
      # tail is complete, and finally remove the per-session storage directory.
      def kill_process!
        [@stdin, @stdout].each { |io| io&.close rescue nil }
        if @pid
          @wait_thread&.join(2) # graceful exit after stdin EOF
          Process.kill('TERM', @pid) if process_alive?
          @wait_thread&.join(5)
          Process.kill('KILL', @pid) if process_alive?
        end
      rescue Errno::ESRCH, Errno::EPERM
        # Already dead, fine
      ensure
        join_stderr_reader(1)
        @stderr&.close rescue nil
        @pid = nil
        @stdin = @stdout = @stderr = nil
        cleanup_storage_directory!
      end

      # Proto-audit drift #15: the per-session tmpdir used to leak on every connect.
      def cleanup_storage_directory!
        return unless @storage_directory

        FileUtils.rm_rf(@storage_directory)
        @storage_directory = nil
      end
    end
  end
end
