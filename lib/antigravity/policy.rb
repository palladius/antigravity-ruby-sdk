# frozen_string_literal: true

require 'json'
require 'fileutils'
require_relative 'policy/constants'

module Antigravity
  # ==========================================================================
  # Antigravity::Policy — Declarative tool-access control for agents.
  #
  # ⚠️  ORDER DOES NOT MATTER!
  #
  # The DSL is declarative, like SQL — not imperative like a script.
  # Rules are evaluated by PRECEDENCE, not by insertion order.
  # You can write `allow` before `deny` or vice versa — same result.
  #
  # Precedence (highest wins):
  #   1. Tool specificity:    specific tool > wildcard (nil)
  #   2. Condition specificity: has `when:` > no `when:`
  #   3. Restrictiveness:      deny > confirm > allow
  #
  # Example — these two policies behave identically:
  #
  #   Policy.define do          Policy.define do
  #     allow :run_command        deny :run_command, when: cmd('rm')
  #     deny :run_command,        allow :run_command
  #       when: cmd('rm')       end
  #   end
  #
  # In both cases, `rm` is denied (conditional deny beats unconditional
  # allow), and everything else is allowed.
  #
  # See policy/constants.rb for curated command/file/tool lists.
  # ==========================================================================
  class Policy

    # ------------------------------------------------------------------
    # Rule — a single allow/deny/confirm entry in a policy.
    # ------------------------------------------------------------------
    class Rule
      attr_reader :action, :tool_name, :condition, :handler, :display_name

      # @param display_name [Symbol, nil] the tool name as written in the DSL
      #   (e.g. :read_file), kept for #to_ruby_dsl; tool_name is the resolved
      #   harness name (e.g. :view_file).
      def initialize(action, tool_name = nil, condition: nil, handler: nil, display_name: nil)
        @action = action
        @tool_name = tool_name
        @condition = condition
        @handler = handler
        @display_name = display_name || tool_name
      end

      def matches?(tool, args)
        return false if @tool_name && @tool_name.to_sym != tool.to_sym
        return false if @condition && !@condition.call(name: tool, args: args)
        true
      end

      # Precedence order (higher = wins):
      # 1. Tool specificity: Specific tool > Wildcard (nil)
      # 2. Condition specificity: Has predicate > No predicate
      # 3. Action restrictiveness: Deny > Confirm > Allow
      def precedence
        specificity = @tool_name ? 1 : 0
        condition_score = @condition ? 1 : 0
        action_score = case @action
                       when :deny then 3
                       when :confirm then 2
                       when :allow then 1
                       else 0
                       end
        [specificity, condition_score, action_score]
      end
    end

    # ------------------------------------------------------------------
    # Constructor & factory methods
    # ------------------------------------------------------------------

    def initialize(&block)
      @rules = []
      @confirm_handler = nil
      instance_eval(&block) if block_given?
    end

    def self.define(&block)
      new(&block)
    end

    def self.allow_all
      new { allow_all }
    end

    def self.deny_all
      new { deny_all }
    end

    # ------------------------------------------------------------------
    # Built-in presets
    # ------------------------------------------------------------------

    # Resolve a preset by name (symbol).
    # @param name [Symbol] :cautious, :console, :default, :turbo, :test, :auto or :riccardo
    # @return [Policy]
    def self.preset(name)
      case name.to_sym
      when :cautious then cautious
      when :console  then console
      when :default  then default
      when :turbo    then turbo
      when :test     then test
      when :auto     then auto
      when :riccardo then riccardo
      else
        raise ArgumentError, "Unknown preset :#{name}. Choose from: #{PRESET_NAMES.map { |n| ":#{n}" }.join(', ')}"
      end
    end

    # 🔒 Cautious — read-only free, confirm everything else, hard-deny destructive.
    # Best for: untrusted environments, production agents.
    # NOTE: cat/head/tail/ls NOT in safe list — they can bypass view_file deny rules.
    def self.cautious
      define do
        deny_all
        READONLY_TOOLS.each { |t| allow t }
        allow :run_command, when: cmd(*SAFE_CMDS, *SAFE_GIT_CMDS)
        deny :run_command, when: cmd(*CATASTROPHIC_CMDS)
        deny :run_command, when: cmd(*RISKY_CMDS)
        deny :run_command, when: cmd(*DESTRUCTIVE_GIT_CMDS)
        WRITE_TOOLS.each { |t| confirm t }
        # 📂 Sandbox dirs: always writable, even in production
        WRITE_TOOLS.each { |t| allow t, when: path(*SANDBOX_DIRS) }
        confirm :run_command
      end
    end

    # ⚖️ Default — balanced: allow reads + writes, confirm dangerous shell, protect sensitive files.
    # Best for: day-to-day development, pair programming with an agent.
    def self.default
      define do
        deny_all
        READONLY_TOOLS.each { |t| allow t }
        WRITE_TOOLS.each { |t| allow t }
        WRITE_TOOLS.each { |t| confirm t, when: path(*SENSITIVE_FILES) }
        allow :run_command
        deny :run_command, when: cmd(*CATASTROPHIC_CMDS)
        confirm :run_command, when: cmd(*RISKY_CMDS)
        confirm :run_command, when: cmd(*DESTRUCTIVE_GIT_CMDS)
      end
    end

    # 🚀 Turbo — wide open with seatbelts: allow everything, only hard-deny catastrophic.
    # Best for: trusted dev environments, rapid prototyping.
    def self.turbo
      define do
        allow_all
        deny :run_command, when: cmd(*CATASTROPHIC_CMDS)
        confirm :run_command, when: cmd(*DESTRUCTIVE_GIT_CMDS)
        WRITE_TOOLS.each { |t| confirm t, when: path(*SENSITIVE_FILES) }
      end
    end

    # 🧪 Test — permissive for test runners, but sandboxed.
    # Best for: CI, test suites, RAILS_ENV=test.
    def self.test
      define do
        allow_all
        deny :run_command, when: cmd(*CATASTROPHIC_CMDS)
        deny :run_command, when: cmd(*DESTRUCTIVE_GIT_CMDS)
        confirm :run_command, when: cmd(*RISKY_CMDS)
        WRITE_TOOLS.each { |t| confirm t, when: path(*SENSITIVE_FILES) }
      end
    end

    # 🎮 Console — interactive REPL mode. Reads free, ASK for everything else.
    # The user is at the keyboard, so confirm is fast. Safety first.
    # Best for: ♦agy> interactive console sessions.
    def self.console
      define do
        deny_all

        # Reads: always free
        READONLY_TOOLS.each { |t| allow t }
        allow :run_command, when: cmd(*SAFE_CMDS, *SAFE_GIT_CMDS, *READ_CMDS)

        # Writes: ASK (user is at keyboard, fast confirm)
        WRITE_TOOLS.each { |t| confirm t }
        WRITE_TOOLS.each { |t| allow t, when: path(*SANDBOX_DIRS) }

        # Shell: ASK by default, DENY catastrophic + rm -rf (always!)
        deny :run_command, when: cmd(*CATASTROPHIC_CMDS)
        deny :run_command, when: cmd(*DESTRUCTIVE_GIT_CMDS)
        deny :run_command, when: cmd('rm -rf')  # ALWAYS blocked in console
        deny :run_command, when: cmd(*RISKY_CMDS)
        confirm :run_command
      end
    end

    # 🔮 Auto — reads RAILS_ENV, RACK_ENV, or ANTIGRAVITY_ENV and picks a preset.
    # Falls back to :default if unrecognized or unset.
    def self.auto
      env = ENV['ANTIGRAVITY_ENV'] || ENV['RAILS_ENV'] || ENV['RACK_ENV']
      preset_name = ENV_MAP.fetch(env.to_s.downcase, :default)
      send(preset_name)
    end

    # ------------------------------------------------------------------
    # DSL methods
    # ------------------------------------------------------------------

    # Human-friendly tool name aliases → harness tool names
    # Harness lifecycle hooks (PRE_TOOL) report built-ins by their proto field
    # names (create_file, edit_file, list_directory, ...): map those too, so one
    # rule gates the tool whatever name it arrives with.
    TOOL_ALIASES = {
      read_file: :view_file,
      read: :view_file,
      write_file: :write_to_file,
      write: :write_to_file,
      create_file: :write_to_file,
      edit: :file_edit,
      edit_file: :file_edit,
      replace_file_content: :file_edit,
      list_directory: :list_dir,
      search_directory: :grep_search,
      find_file: :find,
      shell: :run_command,
      exec: :run_command,
    }.freeze

    def resolve_tool(name)
      return nil unless name
      TOOL_ALIASES.fetch(name.to_sym, name.to_sym)
    end

    def allow(tool_name = nil, file_pattern = nil, **kwargs)
      add_rule(:allow, tool_name, file_pattern, kwargs[:when])
    end

    # @example deny(:read_file, '.env')
    # @example deny(:run_command, when: cmd('rm'))
    def deny(tool_name = nil, file_pattern = nil, **kwargs)
      add_rule(:deny, tool_name, file_pattern, kwargs[:when])
    end

    def confirm(tool_name = nil, file_pattern = nil, **kwargs, &block)
      add_rule(:confirm, tool_name, file_pattern, kwargs[:when], handler: block)
    end

    def allow_all
      allow(nil)
    end

    def deny_all
      deny(nil)
    end

    def confirm_all(&block)
      confirm(nil, &block)
    end

    def on_confirm(&block)
      @confirm_handler = block
    end

    # ------------------------------------------------------------------
    # Introspection
    # ------------------------------------------------------------------

    def inspect
      "#<Policy #{@rules.size} rules>"
    end

    # ------------------------------------------------------------------
    # Dynamic rule injection (for runtime / IRB use)
    # ------------------------------------------------------------------

    # Add a deny rule at runtime.
    # @example policy.deny(:read_file, '.env')
    # @example policy.add_deny(:view_file, when: path('*.env'))
    def add_deny(tool_name = nil, file_pattern = nil, **kwargs)
      deny(tool_name, file_pattern, **kwargs)
      self
    end

    # Add an allow rule at runtime.
    def add_allow(tool_name = nil, file_pattern = nil, **kwargs)
      allow(tool_name, file_pattern, **kwargs)
      self
    end

    # List all rules (for introspection)
    def rules
      @rules
    end

    # ------------------------------------------------------------------
    # Predicate helpers
    #
    # Each helper returns a lambda tagged with #to_dsl so the policy can
    # be round-tripped through #to_ruby_dsl. Plural aliases (cmds/paths)
    # read better with long lists.
    # ------------------------------------------------------------------

    # Substring match on the command line.
    # @example cmd('rm -rf', :sudo)
    def cmd(*patterns)
      patterns = patterns.flatten.map(&:to_s)
      predicate(patterns.size == 1 ? :cmd : :cmds, patterns) do |ctx|
        args = ctx[:args] || {}
        cmd_arg = args[:command_line] || args['command_line'] || args[:CommandLine] || args['CommandLine']
        next false unless cmd_arg

        cmd_arg = cmd_arg.to_s
        patterns.any? { |p| cmd_arg.include?(p) }
      end
    end
    alias cmds cmd

    PATH_ARG_KEYS = %w[path Path file File target Target file_path FilePath target_file TargetFile
                       AbsolutePath absolute_path directory_path DirectoryPath DirectoryPathUri
                       output_path script_path ScriptPath SearchPath].freeze

    # Glob match on any path-like argument (full path OR basename).
    # Globs starting with `~` are expanded to the home directory.
    # @example path('*.key', '.env*', '~/git/sre/*')
    def path(*globs)
      globs = globs.flatten.map(&:to_s)
      expanded = globs.map { |g| g.start_with?('~') ? File.expand_path(g) : g }
      predicate(globs.size == 1 ? :path : :paths, globs) do |ctx|
        args = ctx[:args] || {}
        path_arg = PATH_ARG_KEYS.lazy.map { |k| args[k.to_sym] || args[k] }.find(&:itself)
        next false unless path_arg

        path_arg = path_arg.to_s.sub(%r{\Afile://}, '') # harness sends file:///abs URIs
        full = path_arg.start_with?('~') ? File.expand_path(path_arg) : path_arg
        basename = File.basename(full)
        # Match against full path OR basename (e.g., '.env' matches '/tmp/foo/.env')
        expanded.any? { |g| File.fnmatch?(g, full) || File.fnmatch?(g, basename) }
      end
    end
    alias paths path

    def args_match(**matchers)
      predicate(:args_match, matchers) do |ctx|
        args = ctx[:args] || {}
        matchers.any? do |k, v|
          val = args[k.to_sym] || args[k.to_s]
          val && v.match?(val.to_s)
        end
      end
    end

    # ------------------------------------------------------------------
    # Evaluation engine
    # ------------------------------------------------------------------

    # Evaluate a tool call against the policy.
    # Tool aliases are resolved on BOTH sides: a rule written as
    # `allow :read_file` matches calls to :read_file and :view_file alike.
    # The confirm handler receives the name exactly as it was passed in.
    def evaluate(tool_name, args = {})
      args ||= {}
      resolved = resolve_tool(tool_name)
      matching_rules = @rules.select { |r| r.matches?(resolved, args) }
      best_rule = matching_rules.max_by(&:precedence)

      return { status: :deny } unless best_rule # Default to deny if no rules match

      case best_rule.action
      when :confirm
        handler = best_rule.handler || @confirm_handler
        return { status: :deny } unless handler # fail-closed

        result = handler.call({ name: tool_name, args: args })
        { status: result ? :allow : :deny }
      when :deny
        { status: :deny, reason: 'Denied by policy' }
      else
        { status: :allow }
      end
    end

    # ------------------------------------------------------------------
    # 📥 Gemini CLI importer
    # ------------------------------------------------------------------

    GEMINI_PERMISSION_RE = /\A\s*(?<kind>[a-z_]+)\((?<arg>.*)\)\s*\z/

    # Build a policy from a Gemini CLI config.json `autoApprovedPermissions`
    # list, e.g. "unsandboxed(gcloud container)", "read_file(/repo)".
    # Unmatched calls fall through to deny.
    #
    # @param file_path [String] path to config.json (`~` expanded)
    # @param limit [Integer, nil] import only the first N permissions (gradual adoption)
    # @return [Policy]
    def self.from_gemini_config(file_path, limit: nil)
      data = JSON.parse(File.read(File.expand_path(file_path)))
      perms = Array(data['autoApprovedPermissions'])
      perms = perms.first(limit) if limit
      policy = new
      perms.each { |perm| policy.send(:import_gemini_permission, perm) }
      policy
    end

    # ------------------------------------------------------------------
    # 📤 Ruby DSL exporter
    # ------------------------------------------------------------------

    # Serialize the policy as human-readable Ruby DSL (loadable via eval).
    # Custom lambdas / confirm blocks cannot be serialized and are emitted
    # as comments.
    # @return [String]
    def to_ruby_dsl
      lines = ['# frozen_string_literal: true', '', '# Generated by Antigravity Ruby SDK 🛰️', 'Antigravity.policy do']
      @rules.each { |rule| lines << "  #{rule_to_dsl(rule)}" }
      lines << 'end'
      "#{lines.join("\n")}\n"
    end

    # Write #to_ruby_dsl to a file (parent dirs created).
    # @return [String] the absolute path written
    def save_ruby_dsl(file_path)
      file_path = File.expand_path(file_path)
      FileUtils.mkdir_p(File.dirname(file_path))
      File.write(file_path, to_ruby_dsl)
      file_path
    end

    private

    def add_rule(action, tool_name, file_pattern, condition, handler: nil)
      condition = path(file_pattern) if file_pattern
      @rules << Rule.new(action, resolve_tool(tool_name), condition: condition, handler: handler,
                                                          display_name: tool_name&.to_sym)
      self
    end

    # Wrap a block as a lambda that remembers how it was built.
    def predicate(helper, values, &block)
      lam = lambda { |ctx = nil, **kw| block.call(ctx || kw) }
      lam.define_singleton_method(:to_dsl) do
        if values.is_a?(Hash)
          "#{helper}(#{values.map { |k, v| "#{k}: #{v.inspect}" }.join(', ')})"
        else
          "#{helper}(#{values.map { |v| Policy.dsl_literal(v) }.join(', ')})"
        end
      end
      lam
    end

    def rule_to_dsl(rule)
      head = rule.display_name ? "#{rule.action} #{rule.display_name.inspect}" : "#{rule.action}_all"
      cond = rule.condition
      return "# #{head} # ⚠️ custom block handler not serializable" if rule.handler
      return head unless cond
      return "# #{head}, when: <custom lambda> # ⚠️ not serializable" unless cond.respond_to?(:to_dsl)

      head = "#{rule.action} nil" unless rule.display_name
      "#{head}, when: #{cond.to_dsl}"
    end

    def import_gemini_permission(perm)
      m = GEMINI_PERMISSION_RE.match(perm.to_s)
      return warn("🪵 [Antigravity::Policy] Skipping unrecognized permission: #{perm.inspect}") unless m

      arg = m[:arg].strip
      case m[:kind]
      when 'unsandboxed', 'command', 'run_command', 'shell'
        allow :run_command, when: cmds(arg)
      when 'read_file', 'view_file'
        allow :read_file, when: paths(arg, File.join(arg, '*'))
      when 'write_file', 'edit_file', 'write_to_file'
        allow :write_file, when: paths(arg, File.join(arg, '*'))
      when 'mcp', 'tool'
        allow arg.to_sym
      else
        warn("🪵 [Antigravity::Policy] Skipping unsupported permission kind: #{perm.inspect}")
      end
    end

    public

    # Render a string literal, shortening $HOME to `~`.
    def self.dsl_literal(value)
      str = value.to_s
      home = Dir.home
      str = "~#{str[home.size..]}" if str == home || str.start_with?("#{home}/")
      "'#{str.gsub('\\', '\\\\\\\\').gsub("'", "\\\\'")}'"
    end
  end
end

require_relative 'policy/riccardo'
