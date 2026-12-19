# frozen_string_literal: true

require 'shellwords'
# Interactive REPL console for Antigravity SDK.
# Renders thinking in gray italic, responses in bold cyan.
# Tool calls shown inline. Ctrl-O toggles thinking expansion.
#
# Usage:
#   console = Antigravity::Console.new
#   console.start!
#
# Or via CLI:
#   rv run ruby examples/10_console.rb
#
module Antigravity
  class Console
    THINKING_STYLE = "\e[3;90m"  # italic + gray
    CONTENT_STYLE  = "\e[1;36m"  # bold + cyan
    TOOL_STYLE     = "\e[33m"    # yellow
    DIM_STYLE      = "\e[2m"     # dim
    RESET          = "\e[0m"
    PROMPT         = "\e[31m\u2666\e[0m\e[1;35magy>\e[0m "  # red diamond + bold magenta agy>
    MAX_COLLAPSED  = 76  # max chars for collapsed thinking line

    attr_reader :thinking_expanded, :system_instruction

    CONSOLE_SYSTEM_INSTRUCTION = <<~PROMPT.freeze
      You are Richard, an interactive AI assistant running in the Antigravity Ruby SDK console.
      Be concise and helpful. You have access to filesystem tools (list_dir, view_file, grep_search).
      When asked about your workspace or current directory, report it from your system context.
    PROMPT

    def initialize(system_instruction: nil, workspace: nil, model: nil, policy: nil)
      @system_instruction = system_instruction || CONSOLE_SYSTEM_INSTRUCTION.strip
      @workspace = workspace || Dir.pwd
      @model = model || Antigravity.config.default_model
      @policy = policy || :console
      @thinking_expanded = false
      @workspace_analysis = true
      @agent = nil
      @turn_count = 0
      @tool_start_times = {}
    end

    # Convenience hash for /irb introspection
    def config
      {
        version: Antigravity::VERSION,
        workspace: @workspace,
        policy: @policy,
        model: @model,
        thinking: @thinking_expanded ? :expanded : :collapsed,
        workspace_analysis: @workspace_analysis,
        turn_count: @turn_count,
        conv_id: @agent&.conversation&.conversation_id,
        api_key: mask_secret(ENV['GEMINI_API_KEY']),
        ruby: RUBY_VERSION,
        pid: Process.pid,
      }
    end

    # Mask a secret string: show first 4 + last 4, stars in between
    def mask_secret(str)
      return nil if str.nil? || str.empty?
      return '****' if str.length < 10
      "#{str[0..3]}#{'*' * [str.length - 8, 4].max}#{str[-4..]}"
    end

    # ─── Policy access (for dynamic rule injection) ─────────

    # Returns the live Policy object from the connected agent.
    # Use this to add_deny / add_allow rules at runtime.
    def policy
      @agent&.policy
    end


    # Read a file, but check the policy first.
    # Raises PolicyDeniedError if the policy blocks access.
    # @example read_file('.env')  # => "API_KEY=..."
    # @example deny_file('.env'); read_file('.env')  # => PolicyDeniedError!
    def read_file(path)
      expanded = File.expand_path(path, @workspace || Dir.pwd)
      if policy
        check = policy.evaluate(:view_file, { path: expanded, target_file: expanded, TargetFile: expanded })
        if check[:status] == :deny
          raise Antigravity::PolicyDeniedError, "\e[31m🛡️ DENIED by policy: #{path}\e[0m"
        end
      end
      File.read(expanded)
    end

    # Convenience: deny ALL tools from accessing a file (by basename glob).
    # This is a one-liner for policy.add_deny(nil, when: policy.path(file))
    # @example deny_file('.env')
    def deny_file(filename)
      raise 'No policy loaded' unless policy
      policy.add_deny(nil, when: policy.path(filename))
      policy.add_deny(:run_command, when: policy.cmd(filename))
      puts "\e[2m  🛡️ Denied all access to #{filename}\e[0m"
    end

    # ─── Smart Setters (propagate to agent) ───────────────────

    # Change workspace and notify agent
    def set_workspace(path)
      expanded = File.expand_path(path)
      unless Dir.exist?(expanded)
        puts "\e[31m  ❌ Directory not found: #{expanded}\e[0m"
        return @workspace
      end
      @workspace = expanded
      @agent&.workspace = expanded if @agent.respond_to?(:workspace=)
      puts "\e[2m  📂 Workspace → #{expanded}\e[0m"
      scan = workspace_scan(expanded)
      print_workspace_scan(scan)
      workspace_llm_analysis!(expanded, scan)
      @workspace
    end
    alias_method :cd, :set_workspace

    # Toggle LLM workspace analysis on cd
    def set_workspace_analysis(enabled = true)
      @workspace_analysis = !!enabled
      state = @workspace_analysis ? 'ON 🤖' : 'OFF'
      puts "\e[2m  🔬 Workspace analysis: #{state}\e[0m"
      @workspace_analysis
    end
    # Change policy
    def set_policy(name)
      @policy = name.to_sym
      puts "\e[2m  🛡️ Policy → #{@policy}\e[0m"
      @policy
    end

    # Change model
    def set_model(name)
      @model = name.to_s
      puts "\e[2m  🤖 Model → #{@model}\e[0m"
      @model
    end

    # Shell exec from IRB (convenience)
    def shell(cmd)
      system(cmd)
    end

    # Toggle thinking expansion (collapsed 1-line vs full)
    def toggle_thinking!
      @thinking_expanded = !@thinking_expanded
    end

    # Format thinking text based on current expansion mode
    def format_thinking(text)
      return '' if text.nil? || text.empty?

      if @thinking_expanded
        # Full thinking, each line in gray italic
        lines = text.split("\n").map { |l| "#{THINKING_STYLE}  🤔 #{l}#{RESET}" }
        lines.join("\n")
      else
        # Collapsed: 1 line, truncated at MAX_COLLAPSED chars
        clean = text.gsub("\n", ' ').strip
        display = if clean.length > MAX_COLLAPSED
                    clean[0..MAX_COLLAPSED] + '...'
                  else
                    clean
                  end
        "#{THINKING_STYLE}  🤔 #{display}#{RESET}"
      end
    end

    # Format a tool call for inline display (collapsed or expanded)
    def format_tool_call(name, params_preview, elapsed: nil)
      elapsed_str = elapsed ? " #{DIM_STYLE}[#{elapsed}s]#{RESET}" : ''
      if @thinking_expanded
        "#{TOOL_STYLE}  💾 #{name}(#{params_preview})#{elapsed_str}#{RESET}"
      else
        # Collapsed: tool name + params, truncated, agy-style
        short = "#{name}(#{params_preview})"
        short = short[0..MAX_COLLAPSED] + '...' if short.length > MAX_COLLAPSED
        "#{TOOL_STYLE}  💾 #{short}#{elapsed_str} #{DIM_STYLE}(ctrl+o to expand)#{RESET}"
      end
    end

    # Parse special commands (returns symbol or nil for regular text)
    def parse_command(input)
      stripped = input.strip
      case stripped.downcase
      when '/quit', '/exit', '/q' then :quit
      when '/think', '/t'        then :toggle_thinking
      when '/help', '/h', '/?'   then :help
      when '/verbose', '/v'      then :toggle_verbose
      when '/clear'              then :clear
      when '/policy'             then :show_policy
      when '/irb'                then :irb_mode
      when /^r!\s*/              then :ruby_eval
      when /^!\s*/               then :shell_exec
      else nil
      end
    end

    # Format metadata footer after each response
    def format_metadata(usage:, thinking_size:, tool_calls:, elapsed:)
      tok = usage[:total_token_count] || 0
      prompt_tok = usage[:prompt_token_count] || 0
      cand_tok = usage[:candidates_token_count] || 0
      think_str = thinking_size > 0 ? " | 🧠 #{thinking_size}B" : ''
      tool_str = tool_calls > 0 ? " | 💾 #{tool_calls} tools" : ''
      "#{DIM_STYLE}  🪙 #{tok} tok (#{prompt_tok}->#{cand_tok})#{think_str}#{tool_str} | ⏱️ #{elapsed}s#{RESET}"
    end

    # Help text — dynamic, shows current workspace/policy/state
    def help_text
      policy_name = @policy || :console
      think_state = @thinking_expanded ? 'EXPANDED 🔍' : 'COLLAPSED 📦'
      ws = @workspace || Dir.pwd
      conv_id = @agent&.conversation&.conversation_id&.slice(0, 8) || '?'
      <<~HELP
        #{THINKING_STYLE}╭─ Richard v#{Antigravity::VERSION} (Antigravity Console) ────╮
        │                                                │
        │  ⌘ Commands                                    │
        │  /think  or Ctrl-O  Toggle thinking expansion │
        │  /help              Show this help             │
        │  /quit              Exit console               │
        │  /clear             Clear screen               │
        │  /policy            Show active safety policy   │
        │  /irb               Enter Ruby sub-REPL         │
        │                                                │
        │  ⌘ Shortcuts                                    │
        │  ! <cmd>            Shell exec  (! ls -la)      │
        │  r! <expr>          Ruby eval   (r! 2+2)        │
        │                                                │
        │  ⌘ Legend                                       │
        │  🤔 Thinking  💬 Response  💾 Tools  ⚡ Shell   │
        │                                                │
        │  ⌘ Session                                      │
        │  📂 #{ws[0..38].ljust(39)}│
        │  🛡️  policy:#{policy_name.to_s.ljust(31)}│
        │  🤔 thinking: #{think_state.ljust(27)}│
        │  🎫 conv: #{conv_id.ljust(33)}│
        ╰────────────────────────────────────────────────╯#{RESET}
      HELP
    end

    # Start the interactive REPL loop
    def start!
      print_banner
      setup_agent!
      setup_tool_hooks!
      setup_ctrl_o!
      repl_loop
    ensure
      @agent&.close!
      puts "\n#{DIM_STYLE}👋 Console closed.#{RESET}"
    end

    private

    def print_banner
      puts
      puts "\e[1;35m💎 Richard v#{Antigravity::VERSION}\e[0m #{DIM_STYLE}(Antigravity Console)#{RESET}"
      puts "\e[2m   Type a question, or /help for commands.#{RESET}"
      puts "\e[2m   🤔 #{THINKING_STYLE}Thinking#{RESET} #{DIM_STYLE}|#{RESET} 💬 #{CONTENT_STYLE}Response#{RESET} #{DIM_STYLE}|#{RESET} 💾 #{TOOL_STYLE}Tools#{RESET}"
      puts "\e[2m   Use Ctrl-O to expand thinking and tool execution#{RESET}"
      puts
    end

    def setup_agent!
      print "#{DIM_STYLE}🔌 Connecting to harness...#{RESET} "
      opts = { system_instruction: @system_instruction }
      opts[:workspace] = @workspace if @workspace
      opts[:model] = @model if @model && @model != 'default'
      opts[:policy] = @policy
      @agent = Antigravity::Agent.new(**opts)
      @agent.connect!
      puts "#{Colors.green('connected!')} #{DIM_STYLE}(#{@agent.conversation&.conversation_id&.slice(0, 8)}) 🛡️ policy:#{@policy}#{RESET}"
      puts
    end

    # Hook into agent's tool lifecycle for inline rendering
    # Conversation emits: tool_name, params, result, duration, tool_id
    def setup_tool_hooks!
      return unless @agent&.hooks

      @agent.hooks.on(:tool_call) do |info|
        name = info[:tool_name] || '?'
        # Format params into a short preview
        params_raw = info[:params]
        params_str = case params_raw
                     when Hash then params_raw.values.first.to_s
                     when String then params_raw
                     else params_raw.to_s
                     end
        params_preview = params_str[0..60]
        params_preview += '...' if params_str.length > 60
        puts format_tool_call(name, params_preview)
      end

      @agent.hooks.on(:tool_result) do |info|
        name = info[:tool_name] || '?'
        result_str = info[:result].to_s
        result_size = result_str.bytesize
        duration = info[:duration]
        elapsed_str = duration ? " #{DIM_STYLE}[#{duration.round(1)}s]#{RESET}" : ''

        # Show result preview (first meaningful line, truncated)
        preview = result_str.split("\n").reject(&:empty?).first.to_s
        preview = preview[0..MAX_COLLAPSED] + '...' if preview.length > MAX_COLLAPSED

        if @thinking_expanded
          puts "#{TOOL_STYLE}  ✅ #{name}#{elapsed_str} #{DIM_STYLE}| #{result_size}B#{RESET}"
          puts "#{DIM_STYLE}     ↪ #{preview}#{RESET}" unless preview.empty?
        else
          # Collapsed: single line with result preview
          short_preview = preview[0..40]
          short_preview += '...' if preview.length > 40
          puts "\e[32m  ● #{RESET}#{TOOL_STYLE}#{name}#{elapsed_str}: #{DIM_STYLE}#{short_preview}#{RESET}"
        end
      end

      @agent.hooks.on(:tool_error) do |info|
        name = info[:tool_name] || '?'
        error = info[:error] || 'unknown error'
        puts "\e[31m  💥 #{name} -- #{error.to_s[0..80]}#{RESET}"
      end
    end

    # Set up Ctrl-O keybinding via Reline
    def setup_ctrl_o!
      # Suppress reline stdlib warning (Ruby 3.4 → 3.5 transition)
      old_verbose = $VERBOSE
      $VERBOSE = nil
      require 'reline'
      $VERBOSE = old_verbose

      # Ctrl-O = "\x0F" (ASCII 15)
      # Bind it to toggle thinking expansion
      Reline::LineEditor.prepend(Module.new do
        # We can't easily inject into Reline's key dispatch,
        # so we use a SIGQUIT-like approach with IO
      end)

      # Alternative: use a thread to watch for Ctrl-O on raw stdin
      # This works alongside Reline because we only intercept Ctrl-O
      @ctrl_o_thread = Thread.new do
        Thread.current.name = 'ctrl-o-watcher'
        loop do
          # Check if Ctrl-O toggle was requested via a signal file
          toggle_file = '/tmp/.antigravity_toggle_think'
          if File.exist?(toggle_file)
            File.delete(toggle_file) rescue nil
            toggle_thinking!
            state = @thinking_expanded ? 'EXPANDED' : 'COLLAPSED'
            $stderr.print "\r#{DIM_STYLE}  🧠 Thinking: #{state}#{RESET}\n"
          end
          sleep 0.5
        rescue => e
          break
        end
      end

      # For Reline-based Ctrl-O, we add a custom key binding
      # Reline.add_dialog_proc doesn't help here, but we can
      # use trap on a custom signal. Most pragmatic: SIGUSR1
      trap('USR1') do
        toggle_thinking!
        state = @thinking_expanded ? 'EXPANDED' : 'COLLAPSED'
        $stderr.write "\r#{DIM_STYLE}  🧠 Thinking: #{state} (Ctrl-O)#{RESET}\n"
      end
    rescue => e
      # If Reline or signal setup fails, /think still works
    end

    def repl_loop
      require 'readline'

      # Suppress reline stdlib warning
      old_verbose = $VERBOSE
      $VERBOSE = nil
      require 'reline'
      $VERBOSE = old_verbose

      # Read from stdin pipe if available (non-interactive mode)
      # Each line becomes a separate turn for multi-turn piped sessions:
      #   (echo q1 ; echo q2 ; echo q3) | just rv-console
      if !$stdin.tty? && !$stdin.eof?
        $stdin.each_line do |line|
          input = line.strip
          next if input.empty?
          puts "#{DIM_STYLE}  📨 #{input}#{RESET}"
          dispatch_input(input)
        end
        return
      end

      # Interactive mode with readline
      Readline.completion_proc = proc { |s| ['/help', '/think', '/quit', '/clear', '!'].grep(/^#{Regexp.escape(s)}/) }

      # Ctrl-O binding via GNU Readline macro (not available in Reline)
      # Falls back to setup_ctrl_o! signal approach + /think command
      if Readline.respond_to?(:parse_and_bind)
        Readline.parse_and_bind('"\C-o": "/think\C-j"')
      end

      loop do
        input = Readline.readline(PROMPT, true)
        break if input.nil?  # Ctrl-D

        input = input.strip
        next if input.empty?

        break if dispatch_input(input) == :quit
      end
    end

    # Dispatch a single input line: handle commands or send to LLM.
    # Returns :quit if the session should end, nil otherwise.
    def dispatch_input(input)
      cmd = parse_command(input)
      case cmd
      when :quit
        return :quit
      when :toggle_thinking
        toggle_thinking!
        state = @thinking_expanded ? 'EXPANDED 🔍' : 'COLLAPSED 📦'
        puts "#{DIM_STYLE}  🤔 Thinking display: #{state}#{RESET}"
      when :help
        puts help_text
      when :clear
        print "\e[2J\e[H"
        print_banner
      when :toggle_verbose
        puts "#{DIM_STYLE}  (verbose toggle -- not yet implemented)#{RESET}"
      when :shell_exec
        shell_cmd = input.strip.sub(/^!\s*/, '')
        puts "#{TOOL_STYLE}  ⚡ #{shell_cmd}#{RESET}"
        system(shell_cmd)
        puts
      when :ruby_eval
        expr = input.strip.sub(/^r!\s*/i, '')
        puts "#{TOOL_STYLE}  💎 #{expr}#{RESET}"
        begin
          result = eval(expr, binding, '(richard)', 1)  # rubocop:disable Security/Eval
          puts "#{CONTENT_STYLE}  => #{result.inspect}#{RESET}"
        rescue => e
          puts "\e[31m  ❌ #{e.class}: #{e.message}#{RESET}"
        end
      when :show_policy
        show_policy_info
      when :irb_mode
        irb_loop
      else
        process_prompt(input)
      end
      nil
    end

    # Persistent Ruby sub-REPL. Every line is eval'd.
    # Exit with 'exit', 'quit', or Ctrl-D to return to Richard.
    IRB_PROMPT = "\e[31m💎\e[0mirb> "

    def irb_loop
      puts "\e[1;31m  💊 So you chose the RED pill, Neo!\e[0m"
      puts "#{DIM_STYLE}  💎 Type 'exit' or Ctrl-D to return to Richard.#{RESET}"
      puts "#{DIM_STYLE}  💎 Type @irb_help for available objects.#{RESET}"

      # Prepare @irb_help before capturing binding
      @irb_help = <<~HELP

        \e[1;35m💎 Richard IRB — Available Objects\e[0m

        \e[1m📦 Instance Variables\e[0m
          @agent             Antigravity::Agent instance (connected)
          @workspace         Current working directory (String)
          @policy            Policy preset symbol (:console, :turbo, ...)
          @model             Model name (String or nil)
          @thinking_expanded Thinking display state (true/false)
          @turn_count        Number of LLM turns so far (Integer)
          @system_instruction System prompt (String)
          @irb_help          This help text

        \e[1m🔧 Methods (Smart Setters)\e[0m
          config             Hash with full session state
          cd '/path'         Change workspace (validates dir)
          set_workspace '~/' Same as cd
          set_policy :turbo  Change safety policy
          set_model 'gemini-2.5-flash'  Change model
          toggle_thinking!   Flip thinking expanded/collapsed
          shell 'cmd'        Run shell command
          mask_secret 'key'  Mask a secret string

        \e[1m⌘ Shortcuts\e[0m
          help               This help text
          `cmd`              Shell exec via Ruby backticks

        \e[1m💡 Examples\e[0m
          config                          # full session state
          cd '~/git/sakura'               # change workspace
          set_policy :turbo               # switch policy
          @agent.class                    # => Antigravity::Agent
          @workspace                      # => "/Users/ricc/..."
          Antigravity::VERSION            # => "0.6.0"
          Antigravity::Policy::SAFE_CMDS  # => [:cd, :date, ...]
          mask_secret('AIzaSy...xyz123')  # => "AIza****z123"

        \e[2mType 'exit' to return to Richard.\e[0m
      HELP
      irb_binding = binding  # share console instance context
      loop do
        input = Readline.readline(IRB_PROMPT, true)
        break if input.nil?  # Ctrl-D

        input = input.strip
        next if input.empty?
        break if %w[exit quit].include?(input.downcase)

        # Pretty-print help (avoid inspect noise)
        if %w[@irb_help help].include?(input.downcase)
          puts @irb_help
          next
        end

        # Intercept slash commands — user muscle memory from Richard
        if input.start_with?('/')
          puts "#{DIM_STYLE}  💎 '#{input}' is a Richard command, not Ruby. Type 'exit' to go back.#{RESET}"
          next
        end

        begin
          result = eval(input, irb_binding, '(irb)', 1)  # rubocop:disable Security/Eval
          puts "#{CONTENT_STYLE}  => #{result.inspect}#{RESET}"
        rescue SyntaxError => e
          puts "\e[31m  ❌ SyntaxError: #{e.message.lines.first&.strip}#{RESET}"
        rescue => e
          puts "\e[31m  ❌ #{e.class}: #{e.message}#{RESET}"
        end
      end
      puts "\e[1;37m  Welcome... to the real world, Neo. 🕶️\e[0m"
    end

    def show_policy_info
      policy_name = @policy || :console
      puts
      puts "#{TOOL_STYLE}  🛡️  Active Policy: :#{policy_name}#{RESET}"
      puts "#{DIM_STYLE}  ╭──────────────────────────────────────────╮#{RESET}"
      puts "#{DIM_STYLE}  │  ✅ AUTO-ALLOW                           │#{RESET}"
      puts "#{DIM_STYLE}  │  #{RESET}  Read tools (view_file, grep, list_dir)"
      puts "#{DIM_STYLE}  │  #{RESET}  Safe cmds (ls, pwd, echo, cat, head...)"
      puts "#{DIM_STYLE}  │  #{RESET}  Safe git (status, log, diff, branch)"
      puts "#{DIM_STYLE}  │                                          │#{RESET}"
      puts "#{TOOL_STYLE}  │  ⚠️  CONFIRM (ASK)                       │#{RESET}"
      puts "#{DIM_STYLE}  │  #{RESET}  Write tools (file_edit, write_to_file)"
      puts "#{DIM_STYLE}  │  #{RESET}  All other shell commands"
      puts "#{DIM_STYLE}  │                                          │#{RESET}"
      puts "\e[31m  │  🚫 HARD DENY (BLOCKED)                  │#{RESET}"
      puts "#{DIM_STYLE}  │  #{RESET}  rm -rf, mkfs, dd, shutdown, reboot"
      puts "#{DIM_STYLE}  │  #{RESET}  git push --force, git reset --hard"
      puts "#{DIM_STYLE}  ╰──────────────────────────────────────────╯#{RESET}"
      puts "#{DIM_STYLE}  📂 workspace: #{@workspace || Dir.pwd}#{RESET}"
      puts "#{DIM_STYLE}  Override: Console.new(policy: :turbo)#{RESET}"
      puts
    end

    def process_prompt(prompt)
      @turn_count += 1

      thinking_buf = []
      content_buf = []
      started_at = Process.clock_gettime(Process::CLOCK_MONOTONIC)
      thinking_line_printed = false

      response = @agent.ask(prompt) do |chunk|
        if chunk.thinking?
          thinking_buf << chunk.thinking
          # Print thinking inline (collapsed or expanded)
          if @thinking_expanded
            # Stream each thinking delta
            print "#{THINKING_STYLE}#{chunk.thinking}#{RESET}"
          else
            # Overwrite single line with latest thinking preview
            combined = thinking_buf.join
            display = combined.gsub("\n", ' ').strip
            display = display[-MAX_COLLAPSED..] || display  # show tail
            display = display[0..MAX_COLLAPSED] + '...' if display.length > MAX_COLLAPSED
            print "\r\e[K#{THINKING_STYLE}  🤔 #{display}#{RESET}"
            thinking_line_printed = true
          end
        end

        if chunk.content?
          # Clear thinking line before first content
          if thinking_line_printed
            print "\r\e[K"
            # Print final collapsed thinking summary
            total_think = thinking_buf.join
            puts format_thinking(total_think) unless total_think.empty?
            thinking_line_printed = false
          end
          content_buf << chunk.content
          print "#{CONTENT_STYLE}#{chunk.content}#{RESET}"
        end
      end

      # Ensure we close the thinking line if no content followed
      if thinking_line_printed
        print "\r\e[K"
        total_think = thinking_buf.join
        puts format_thinking(total_think) unless total_think.empty?
      end

      elapsed = (Process.clock_gettime(Process::CLOCK_MONOTONIC) - started_at).round(1)
      puts unless content_buf.empty?

      # Metadata footer
      thinking_size = thinking_buf.join.bytesize
      puts format_metadata(
        usage: response.usage,
        thinking_size: thinking_size,
        tool_calls: response.tool_calls_count,
        elapsed: elapsed
      )
      puts
    end

    # ─── Workspace Discovery ─────────────────────────────────

    # Well-known files to detect with labels
    WELL_KNOWN_FILES = {
      'Gemfile'          => '💎 Ruby',
      'package.json'     => '📦 Node.js',
      'pyproject.toml'   => '🐍 Python (uv/poetry)',
      'requirements.txt' => '🐍 Python',
      'go.mod'           => '🐹 Go',
      'Cargo.toml'       => '🦀 Rust',
      'GEMINI.md'        => '🤖 Agent rules',
      'AGENTS.md'        => '🤖 Agent rules',
      'justfile'         => '⚙️ Just',
      'Makefile'         => '⚙️ Make',
      'Rakefile'         => '⚙️ Rake',
      'Dockerfile'       => '🐳 Docker',
      'docker-compose.yml' => '🐳 Docker Compose',
    }.freeze

    # Scan a workspace directory and return a summary hash.
    # Purely deterministic — no LLM calls.
    def workspace_scan(path)
      detected = []

      # File count (excluding hidden dirs like .git)
      file_count = Dir.glob(File.join(path, '**', '*'), File::FNM_DOTMATCH)
                      .count { |f| File.file?(f) && !f.include?('/.git/') }

      # Size (human-readable)
      size = `du -sh #{Shellwords.escape(path)} 2>/dev/null`.split("\t").first&.strip || '?'

      # Detect well-known files
      WELL_KNOWN_FILES.each do |filename, label|
        full = File.join(path, filename)
        detected << "#{filename} (#{label})" if File.exist?(full)
      end

      # Detect .gemini/ directory
      gemini_dir = File.join(path, '.gemini')
      if Dir.exist?(gemini_dir)
        settings = File.exist?(File.join(gemini_dir, 'settings.json'))
        detected << ".gemini/ (#{settings ? 'settings.json found' : 'configured'})"
      end

      # Detect .agents/ directory
      agents_dir = File.join(path, '.agents')
      detected << '.agents/ (agent skills)' if Dir.exist?(agents_dir)

      # Read VERSION file
      version_file = File.join(path, 'VERSION')
      if File.exist?(version_file)
        ver = File.read(version_file).strip
        detected << "VERSION: #{ver}"
      end

      # Git branch
      git_branch = nil
      git_dir = File.join(path, '.git')
      if Dir.exist?(git_dir)
        # symbolic-ref works on unborn branches (fresh `git init`, no commit yet);
        # rev-parse covers detached HEADs (returns 'HEAD').
        dir = Shellwords.escape(path)
        git_branch = `cd #{dir} && (git symbolic-ref --short -q HEAD || git rev-parse --abbrev-ref HEAD) 2>/dev/null`.strip
        git_branch = nil if git_branch.empty?
      end

      {
        file_count: file_count,
        size: size,
        detected: detected,
        git_branch: git_branch,
      }
    end

    # Pretty-print workspace scan results to console
    def print_workspace_scan(scan)
      parts = ["#{scan[:file_count]} files", scan[:size]]
      parts << "branch:#{scan[:git_branch]}" if scan[:git_branch]
      puts "#{DIM_STYLE}  📊 #{parts.join(' | ')}#{RESET}"

      scan[:detected].each do |item|
        puts "#{DIM_STYLE}     🔍 #{item}#{RESET}"
      end
    end

    # Ask the LLM to describe the workspace. Streams response inline.
    # Only works when @agent is connected and @workspace_analysis is true.
    def workspace_llm_analysis!(path, scan)
      return unless @workspace_analysis && @agent

      # Build a concise context from the scan
      context_parts = ["Workspace: #{path}"]
      context_parts << "#{scan[:file_count]} files, #{scan[:size]}"
      context_parts << "Git branch: #{scan[:git_branch]}" if scan[:git_branch]
      context_parts += scan[:detected].map { |d| "  - #{d}" } unless scan[:detected].empty?

      prompt = <<~PROMPT
        I just cd'd into a new workspace. Here is what I know:
        #{context_parts.join("\n")}

        In 3-5 lines, tell me: What is this project? What's the tech stack and architecture?
        Be concise and specific. No greetings.
      PROMPT

      puts "#{DIM_STYLE}  🤖 Analyzing workspace...#{RESET}"
      process_prompt(prompt)
    end
  end
end


