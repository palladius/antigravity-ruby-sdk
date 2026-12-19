# frozen_string_literal: true

require 'json'
require 'securerandom'
require 'set'

module Antigravity
  # Manages a multi-turn conversation with the harness over WebSocket.
  # Handles the event loop: send InputEvent, receive OutputEvents, dispatch tools.
  #
  # Mirrors Python SDK's Conversation class:
  #   - history, turn_count, conversation_id
  #   - last_turn_usage, total_usage
  class Conversation
    attr_reader :conversation_id, :history, :turn_count, :total_usage, :last_turn_usage

    def initialize(ws_client:, tool_runner: nil, hooks: nil)
      @ws = ws_client
      @tool_runner = tool_runner || ToolRunner.new
      @hooks = hooks
      @conversation_id = nil
      @history = []
      @turn_count = 0
      @total_usage = empty_usage
      @last_turn_usage = nil
      @initialized = false
      @handled_tool_calls = {}      # toolCall.id => true (dedupe, drift #1)
      @pre_tool_decisions = {}      # callId => run_pre_tool result (decided via PRE_TOOL hook)
      @answered_steps = {}          # [trajectoryId, stepIndex] => true (confirmations/questions)
    end

    # Initialize the conversation session with the harness.
    # Sends InitializeConversationEvent (protobuf JSON format), receives response.
    def initialize_session!(harness_config:)
      # harness_config IS the InitializeConversationEvent JSON:
      # { config: { models: [...], workspaces: [...], ... } }
      @ws.send_json(harness_config)

      # Wait for InitializeConversationResponse
      msg = @ws.receive_json(timeout: 30)
      raise ProtocolError, 'No response to InitializeConversationEvent' unless msg

      if (init_resp = msg[:initializeConversationResponse])
        @conversation_id = init_resp[:cascadeId]
        @initialized = true
      else
        # Some harness versions may wrap differently
        @conversation_id = msg[:cascadeId] || msg.dig(:config, :cascadeId) || SecureRandom.uuid
        @initialized = true
      end

      self
    end

    # Send a user message and collect the full response.
    # Yields streaming chunks if a block is given.
    #
    # @param prompt [String] user message
    # @return [Message] the complete response
    def chat(prompt, timeout: Antigravity.config.timeout_llm, &block)
      raise ProtocolError, 'Session not initialized' unless @initialized

      @turn_count += 1
      @last_turn_usage = empty_usage
      @usage_at_turn_start = @total_usage.dup

      # GHI #18: Drain any stale messages from the WebSocket buffer before sending
      # a new prompt. This prevents leftover FULLY_IDLE from previous turns or init
      # from being consumed by collect_response.
      drain_stale_messages

      # Send user input. InputEvent.user_input is a UserInput message with repeated
      # parts (text | media | slash_command): a bare string is silently dropped by
      # localharness and the turn hangs until timeout (GHI #34).
      input_event = {
        userInput: { parts: [{ text: prompt.to_s }] }
      }
      @ws.send_json(input_event)

      # Collect response
      collect_response(timeout: timeout, &block)
    end

    def initialized?
      @initialized
    end

    # Generate a session summary hash (mirrors Python's metadata)
    def session_summary(model: nil)
      {
        conversation_id: @conversation_id,
        turn_count: @turn_count,
        total_tokens: @total_usage[:total_token_count],
        prompt_tokens: @total_usage[:prompt_token_count],
        candidates_tokens: @total_usage[:candidates_token_count],
        model: model
      }
    end

    private

    # GHI #18: Non-blocking drain of stale WebSocket messages (FULLY_IDLE leftovers).
    # During gaps between turns (e.g. voice transcription taking 5-10s), the harness
    # may send trajectory updates that would confuse the next collect_response call.
    def drain_stale_messages
      drained = 0
      loop do
        msg = @ws.receive_json(timeout: 0.05, idle_timeout: 0.05) rescue nil
        break unless msg
        drained += 1
        @hooks&.emit(:ws_message, { _debug: 'drained_stale_message', message_keys: msg.keys, drained_count: drained })
      end
      @hooks&.emit(:ws_message, { _debug: 'drain_complete', count: drained }) if drained > 0
    end

    def collect_response(timeout: Antigravity.config.timeout_llm, &block)
      text_parts = []
      thinking_parts = []
      steps = []
      tool_calls_count = 0
      finished = false
      finished_at = nil
      seen_any_step = false          # GHI #18: track if we've seen real work from this turn
      builtin_steps = Set.new
      builtin_emitted = Set.new
      turn_started_at = Process.clock_gettime(Process::CLOCK_MONOTONIC)

      @ws.each_message(timeout: timeout) do |msg|
        @hooks&.emit(:ws_message, msg)

        if (step = msg[:stepUpdate])
          seen_any_step = true
          step_record = parse_step(step)
          steps << step_record
          handle_system_error!(step)

          # Text delta — stream it (only from model aimed at user, not tool descriptions or error steps)
          is_model_step = step[:source].to_s =~ /MODEL|model|3/
          is_target_user = step[:target].to_s =~ /USER|user|1/
          is_error_step = step[:state].to_s =~ /ERROR|error|4/ || step[:errorMessage]

          if step[:textDelta] && !step[:textDelta].empty? && is_model_step && is_target_user && !is_error_step
            text_parts << step[:textDelta]
            chunk = Chunk.new(
              content: step[:textDelta],
              role: :assistant
            )
            block&.call(chunk)
          end

          # Thinking delta — stream it as a thinking chunk
          if step[:thinkingDelta] && !step[:thinkingDelta].empty?
            thinking_parts << step[:thinkingDelta]
            thinking_chunk = Chunk.new(
              content: '',
              thinking: step[:thinkingDelta],
              role: :assistant
            )
            block&.call(thinking_chunk)
          end

          # Interactive requests (STATE_WAITING_FOR_USER): answer or the turn hangs.
          handle_tool_confirmation(step) if step[:toolConfirmationRequest]
          handle_questions_request(step) if step[:questionsRequest]

          # NOTE: step[:customTool] is a display-only record repeated on every
          # ACTIVE/DONE update; custom tools run ONLY on the top-level toolCall
          # event (like the Python SDK). Executing here ran them ~5x (drift #1).

          # Harness built-in tool actions: the same step is re-sent on every
          # ACTIVE/DONE update, so count it once per (trajectory, step) and emit
          # the :tool_call event once, as soon as its description is known.
          if step_record[:target] == :environment && step_record[:source] == :model && !step[:customTool]
            builtin_key = [step[:trajectoryId], step[:stepIndex]]
            tool_calls_count += 1 if builtin_steps.add?(builtin_key)

            # Smart tool name extraction from textDelta content
            # Examples: "Web search for prime counts" -> WebSearch("prime counts")
            #           "Read /etc/hosts" -> Read("/etc/hosts")
            #           "Running `ls -la`" -> RunCommand("ls -la")
            tool_name, tool_params = parse_builtin_tool_text((step[:textDelta] || step[:text] || '').strip)
            if !tool_name.empty? && builtin_emitted.add?(builtin_key)
              @hooks&.emit(:tool_call, { tool_name: tool_name, params: { action: tool_params }, builtin: true })
            end
          end

          # Finished? Model response to user with DONE state AND text collected.
          # NOTE: DONE can arrive before text deltas, so we require text here.
          # For tool-only turns (no text), FULLY_IDLE below is the authoritative stop.
          if is_model_step && is_target_user && !is_error_step && step[:state] && step[:state].to_s =~ /DONE|done|2/ && !text_parts.empty?
            finished = true
          end
        end

        # Top-level tool call (custom tools are sent as separate messages, not in stepUpdate)
        if (tool_call = msg[:toolCall])
          seen_any_step = true
          tool_calls_count += 1 if handle_tool_call(tool_call)
        end

        # Lifecycle hooks (PRE_TOOL gates harness built-ins) and policy decisions.
        handle_call_hook_request(msg[:callHookRequest]) if msg[:callHookRequest]
        handle_policy_decision_request(msg[:policyDecisionRequest]) if msg[:policyDecisionRequest]

        # Usage update — do NOT set seen_any_step here!
        # usageUpdate can leak from the previous turn and trick the GHI #18
        # stale-FULLY_IDLE guard into accepting a stale FULLY_IDLE as real.
        if (usage = msg[:usageUpdate])
          update_usage(usage)
        end

        # Trajectory state: STATE_FULLY_IDLE / STATE_CANCELLED = turn complete (authoritative signal from harness)
        # GHI #18 + #24 FIX: Only honor FULLY_IDLE if we've seen at least one stepUpdate or toolCall
        # (NOT usageUpdate — it leaks across turns) from this turn, OR if enough time has elapsed
        # (2s) that this can't be a stale leftover. A stale FULLY_IDLE from a previous turn sitting
        # in the WebSocket buffer was causing collect_response to return immediately with 0B text.
        # Only the MAIN trajectory (== cascadeId) ends the turn: subagents go idle too (drift #8).
        traj = msg[:trajectoryStateUpdate]
        traj = nil if traj && traj[:trajectoryId] && @conversation_id && traj[:trajectoryId] != @conversation_id
        if traj
          if traj[:state].to_s =~ /FULLY_IDLE|CANCELLED/
            if seen_any_step
              finished = true
              finished_at = Time.now
            else
              # Stale FULLY_IDLE — skip it (likely leftover from previous turn or init)
              @hooks&.emit(:ws_message, { _debug: 'skipped_stale_fully_idle', seen_any_step: seen_any_step })
            end
          end
        end

        # Stop conditions (in priority order):
        # 1. Session end — always hard-stop immediately
        # 2. Finished (DONE or FULLY_IDLE) WITH text — short drain for trailing usage
        # 3. Finished WITHOUT text but with steps — model was working (thinking),
        #    text is likely still in-flight. Drain longer (3s) to catch it. (GHI #24)
        # 4. Not finished but text started — idle timeout for more text
        if msg.key?(:sessionEndResponse)
          :stop
        elsif finished && !text_parts.empty?
          [:idle_timeout, 0.5]
        elsif finished && text_parts.empty?
          # FULLY_IDLE arrived but no text yet — wait longer for trailing text
          [:idle_timeout, 3.0]
        elsif !text_parts.empty?
          [:idle_timeout, 3.0]
        end
      end

      # Build final message
      Message.new(
        content: text_parts.join,
        role: :assistant,
        thinking: thinking_parts.join,
        steps: steps,
        tool_calls_count: tool_calls_count,
        usage: @last_turn_usage.dup
      )
    end

    # Handle a top-level toolCall message from the harness (the ONLY place
    # custom tools run). Format: {id:, name:, argumentsJson: "{...}"}.
    # Always answers with exactly one toolResponse: responseJson on success,
    # errorMessage on deny / unknown tool / exception (Python SDK parity).
    # @return [Boolean] false if this call id was already handled
    def handle_tool_call(tool_call)
      tool_id = tool_call[:id]
      return false if tool_id && @handled_tool_calls[tool_id]

      @handled_tool_calls[tool_id] = true if tool_id
      tool_name = tool_call[:name]
      args = parse_arguments(tool_call)
      @hooks&.emit(:tool_call, { tool_name: tool_name, params: args, tool_id: tool_id })

      started_at = Process.clock_gettime(Process::CLOCK_MONOTONIC)
      elapsed = -> { Process.clock_gettime(Process::CLOCK_MONOTONIC) - started_at }
      response = { id: tool_id }

      begin
        # Already decided by the PRE_TOOL lifecycle hook? Don't ask twice.
        policy_check = @pre_tool_decisions.delete(tool_id) || run_pre_tool(tool_name, args)

        if policy_check[:allowed]
          raw_result = @tool_runner.execute(tool_name, **args.transform_keys(&:to_sym))
          result = @hooks ? @hooks.run_post_tool(tool_name, args, raw_result) : raw_result
          @hooks&.emit(:tool_result, { tool_name: tool_name, result: result.to_s, duration: elapsed.call, tool_id: tool_id })
          if result.is_a?(Hash) && result.keys.map(&:to_sym) == [:error]
            response[:errorMessage] = result.values.first.to_s
          else
            response[:responseJson] = JSON.generate(result.is_a?(Hash) ? result : { result: result.to_s })
          end
        else
          reason = policy_check[:reason]
          @hooks&.emit(:tool_blocked, { tool: tool_name, reason: reason })
          blocked = "❌ TOOL BLOCKED: #{reason}"
          # post_tool + tool_result keep AgentLogger's call/result pairing
          blocked = @hooks.run_post_tool(tool_name, args, blocked) if @hooks
          @hooks&.emit(:tool_result, { tool_name: tool_name, result: blocked.to_s, duration: elapsed.call, tool_id: tool_id })
          response[:errorMessage] = blocked.to_s
        end
      rescue StandardError => e
        @hooks&.emit(:tool_error, { tool_name: tool_name, error: e.message, duration: elapsed.call, tool_id: tool_id })
        response[:errorMessage] = e.is_a?(ToolNotFoundError) ? e.message : "#{e.class}: #{e.message}"
      end

      @ws.send_json({ toolResponse: response })
      true
    end

    def parse_arguments(call)
      args_json = call[:argumentsJson] || call[:arguments_json]
      args = if args_json.is_a?(String) && !args_json.empty?
               JSON.parse(args_json, symbolize_names: true)
             elsif call[:arguments].is_a?(Hash) && !call[:arguments].key?(:fields)
               call[:arguments]
             else
               {}
             end
      args.is_a?(Hash) ? args.transform_keys(&:to_sym) : {}
    rescue JSON::ParserError
      {}
    end

    def run_pre_tool(tool_name, args)
      @hooks ? @hooks.run_pre_tool(tool_name, args) : { allowed: true }
    end

    # ------------------------------------------------------------------
    # Lifecycle hooks: OutputEvent.callHookRequest -> InputEvent.callHookResponse
    # ------------------------------------------------------------------

    # PRE_TOOL runs the before_tool_call hooks (and thus Policy) for EVERY
    # tool, harness built-ins included. Other hook types get emptyResult so
    # the harness never waits on us.
    def handle_call_hook_request(req)
      resp = { requestId: req[:requestId] }
      if (pta = req[:preToolArgs])
        tool_name = pta[:toolName].to_s
        begin
          decision = run_pre_tool(tool_name, parse_arguments(pta))
          @pre_tool_decisions[pta[:callId]] = decision if pta[:callId] && !pta[:callId].to_s.empty?
          resp[:preToolResult] = if decision[:allowed]
                                   { decision: 'ALLOW' }
                                 else
                                   @hooks&.emit(:tool_blocked, { tool: tool_name, reason: decision[:reason], builtin: true })
                                   { decision: 'DENY', reason: decision[:reason].to_s }
                                 end
        rescue StandardError => e
          resp[:errorMessage] = "before_tool_call hook raised #{e.class}: #{e.message}"
        end
      else
        resp[:emptyResult] = {}
      end
      @ws.send_json({ callHookResponse: resp })
    end

    # Harness asks for confirmation (STATE_WAITING_FOR_USER). Accept unless a
    # before_tool_call hook denies the pending action. Answer once per step.
    def handle_tool_confirmation(step)
      key = [step[:trajectoryId], step[:stepIndex]]
      return if @answered_steps[key]

      @answered_steps[key] = true
      tool_name, args = step_action(step)
      accepted = begin
        run_pre_tool(tool_name, args)[:allowed]
      rescue StandardError
        false # fail-closed
      end
      @ws.send_json({ toolConfirmation: { trajectoryId: step[:trajectoryId], stepIndex: step[:stepIndex], accepted: accepted } })
    end

    # ask_question from the model: no UI here, so cancel (Python default).
    def handle_questions_request(step)
      key = [step[:trajectoryId], step[:stepIndex]]
      return if @answered_steps[key]

      @answered_steps[key] = true
      @ws.send_json({ questionResponse: { trajectoryId: step[:trajectoryId], stepIndex: step[:stepIndex], cancelled: true } })
    end

    # We never send policyConfig, so no harness-side rule can match.
    def handle_policy_decision_request(req)
      @ws.send_json({ policyDecisionResponse: { requestId: req[:requestId], outcome: 'POLICY_EVALUATION_OUTCOME_NO_MATCH' } })
    end

    # StepUpdate action payload fields (JSON camelCase) -> SDK tool name.
    STEP_ACTION_FIELDS = {
      createFile: 'create_file', editFile: 'edit_file', findFile: 'find_file',
      listDirectory: 'list_directory', runCommand: 'run_command', searchDirectory: 'search_directory',
      viewFile: 'view_file', invokeSubagent: 'invoke_subagent', runWorkflow: 'run_workflow',
      generateImage: 'generate_image', searchWeb: 'search_web', readUrlContent: 'read_url_content',
      finish: 'finish', skillLookup: 'skill_lookup'
    }.freeze

    def step_action(step)
      if (ct = step[:customTool]) && (tc = ct[:toolCall] || ct)
        return [tc[:name].to_s, parse_arguments(tc)]
      end

      field, name = STEP_ACTION_FIELDS.find { |f, _| step[f].is_a?(Hash) }
      field ? [name, step[field].transform_keys(&:to_sym)] : ['unknown', {}]
    end

    # Parse textDelta from builtin tool steps to extract a meaningful name + params.
    # The harness sends freeform text like "Web search for prime counts",
    # "Read /etc/hosts", "Running `ls -la`", etc. We parse these into
    # structured (name, params) pairs for pretty console rendering.
    #
    # Returns: [tool_name, params_string]
    def parse_builtin_tool_text(text)
      return ['', ''] if text.nil? || text.strip.empty?

      case text.strip
      # Web search: "Web search for X" or "Searching the web for X"
      when /\b(?:web\s*search|search(?:ing)?(?:\s+the\s+web)?)\s+(?:for\s+)?(.+)/i
        ['WebSearch', $1.strip[0..60]]
      # File read: "Read /path/to/file" or "Reading file /path"
      when /\b(?:read(?:ing)?)\s+(?:file\s+)?([\/~].+)/i
        ['Read', $1.strip.split.first[0..60]]
      # File write: "Write to /path" or "Writing /path"
      when /\b(?:writ(?:e|ing))\s+(?:to\s+)?([\/~].+)/i
        ['Write', $1.strip.split.first[0..60]]
      # Edit: "Edit /path" or "Editing file"
      when /\b(?:edit(?:ing)?)\s+(?:file\s+)?([\/~].+)/i
        ['Edit', $1.strip.split.first[0..60]]
      # List directory: "List /path" or "Listing directory"
      when /\b(?:list(?:ing)?)\s+(?:dir(?:ectory)?\s+)?([\/~].+)/i
        ['ListDir', $1.strip.split.first[0..60]]
      # Run command: "Running `cmd`" or "Run command: cmd"
      when /\b(?:runn?(?:ing)?)\s+(?:command:?\s+)?[`"]?(.+?)[`"]?\s*$/i
        ['RunCommand', $1.strip[0..60]]
      # Grep/search: "Searching for X in /path" or "Grep"
      when /\b(?:grep|search(?:ing)?)\s+(?:for\s+)?(.+)/i
        ['Search', $1.strip[0..60]]
      # Generic: use first word as tool name, rest as params
      else
        words = text.strip.split(/\s+/, 2)
        name = words[0].to_s.gsub(/[^a-zA-Z0-9_]/, '').capitalize
        params = words[1].to_s[0..60]
        name.empty? ? ['', ''] : [name, params]
      end
    end

    FATAL_HTTP_CODES = [400, 401, 403].freeze

    # GHI #34: platform-level errors (source=SYSTEM, state=ERROR) used to be swallowed,
    # so a bad key or an overloaded model looked like a 40 s "WebSocket read timeout".
    # Same policy as the official Python SDK: auth-like codes raise, the rest warn loudly
    # (the harness may retry, e.g. HTTP 503 "high demand").
    def handle_system_error!(step)
      return unless step[:source].to_s.match?(/SYSTEM/i) && step[:state].to_s.match?(/ERROR/i)

      http_code = (step.dig(:error, :httpCode) || step.dig(:error, :http_code)).to_i
      message = step[:errorMessage].to_s.empty? ? 'System error occurred.' : step[:errorMessage]
      raise HarnessStepError, "🔌 localharness system error (HTTP #{http_code}): #{message}" if FATAL_HTTP_CODES.include?(http_code)

      $stderr.puts "⚠️  [Antigravity] localharness system step error (HTTP #{http_code}): #{message}"
    end

    def parse_step(step)
      {
        step_index: step[:stepIndex],
        state: parse_state(step[:state]),
        source: parse_source(step[:source]),
        target: parse_target(step[:target]),
        text_delta: step[:textDelta],
        text: step[:text],
        thinking_delta: step[:thinkingDelta],
        error: step[:errorMessage],
        cascade_id: step[:cascadeId],
        trajectory_id: step[:trajectoryId]
      }
    end

    def parse_state(val)
      case val.to_s
      when /ACTIVE|1/ then :active
      when /DONE|2/   then :done
      when /WAITING|3/ then :waiting
      when /ERROR|4/  then :error
      else :unknown
      end
    end

    def parse_source(val)
      case val.to_s
      when /SYSTEM|1/ then :system
      when /USER|2/   then :user
      when /MODEL|3/  then :model
      else :unknown
      end
    end

    def parse_target(val)
      case val.to_s
      when /USER|1/        then :user
      when /MODEL|2/       then :model
      when /ENVIRONMENT|3/ then :environment
      else :unknown
      end
    end

    # usageUpdate.total is CUMULATIVE for the session (Python replaces, never
    # adds: drift #7). last_turn_usage = total - total at turn start.
    def update_usage(usage)
      meta = usage[:total] || usage[:cumulativeUsage] || usage
      @total_usage = {
        prompt_token_count: meta[:promptTokenCount].to_i,
        candidates_token_count: meta[:candidatesTokenCount].to_i,
        thoughts_token_count: meta[:thoughtsTokenCount].to_i,
        total_token_count: meta[:totalTokenCount].to_i,
        cached_content_token_count: meta[:cachedContentTokenCount].to_i
      }
      base = @usage_at_turn_start || empty_usage
      @last_turn_usage = @total_usage.to_h { |k, v| [k, [v - base[k].to_i, 0].max] }
    end

    def empty_usage
      {
        prompt_token_count: 0,
        candidates_token_count: 0,
        thoughts_token_count: 0,
        total_token_count: 0,
        cached_content_token_count: 0
      }
    end

    def next_seq
      @seq_counter ||= 0
      @seq_counter += 1
    end
  end
end
