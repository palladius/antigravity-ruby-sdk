# frozen_string_literal: true

# Protocol-parity specs vs the official Python SDK (google-antigravity 0.1.24).
# Message shapes come from a live localharness capture (gemini-3.5-flash),
# see docs/USER_GUIDE.md "Wire protocol".

require 'spec_helper'

RSpec.describe Antigravity::Conversation, 'protocol parity (Python SDK 0.1.24)' do
  # Replays scripted messages; records everything sent.
  let(:ws_class) do
    Class.new do
      attr_reader :sent

      def initialize(messages)
        @messages = messages.dup
        @sent = []
      end

      def send_json(msg) = @sent << msg

      def receive_json(timeout: 30, idle_timeout: nil)
        return nil if timeout <= 0.1

        @messages.shift
      end

      def each_message(timeout: 30)
        loop do
          msg = receive_json(timeout: timeout)
          break unless msg
          break if yield(msg) == :stop
        end
      end
    end
  end

  let(:tool_runner) { Antigravity::ToolRunner.new }
  let(:hooks) { Antigravity::Hooks.new }
  let(:calls) { [] }
  let(:cid) { 'cascade-main' }

  before do
    seen = calls
    tool_runner.register(Antigravity::Tool::Dynamic.new('get_weather', description: 'w') { |city:| seen << city; 'sunny' })
  end

  def build(messages)
    ws = ws_class.new(messages)
    conv = described_class.new(ws_client: ws, tool_runner: tool_runner, hooks: hooks)
    conv.instance_variable_set(:@initialized, true)
    conv.instance_variable_set(:@conversation_id, cid)
    [conv, ws]
  end

  def custom_tool_step(state)
    { stepUpdate: { trajectoryId: cid, stepIndex: 1, state: state, source: 'SOURCE_MODEL', target: 'TARGET_ENVIRONMENT',
                    customTool: { toolCall: { id: 'call_1', name: 'get_weather', argumentsJson: '{"city":"Rome"}' } } } }
  end

  def text_done(text = 'Rome is sunny.')
    { stepUpdate: { trajectoryId: cid, stepIndex: 2, state: 'STATE_DONE', source: 'SOURCE_MODEL', target: 'TARGET_USER',
                    textDelta: text } }
  end

  def idle(traj = cid) = { trajectoryStateUpdate: { trajectoryId: traj, state: 'STATE_FULLY_IDLE' } }

  def tool_responses(ws) = ws.sent.select { |m| m.key?(:toolResponse) }

  describe 'custom tool dispatch (drift #1)' do
    it 'runs the tool ONCE: only on the top-level toolCall, never on display-only customTool steps' do
      conv, ws = build([
        custom_tool_step('STATE_ACTIVE'), custom_tool_step('STATE_ACTIVE'), custom_tool_step('STATE_ACTIVE'),
        { toolCall: { id: 'call_1', name: 'get_weather', argumentsJson: '{"city":"Rome"}', trajectoryId: cid } },
        custom_tool_step('STATE_DONE'), text_done, idle
      ])
      res = conv.chat('weather?')
      expect(calls).to eq(['Rome'])
      expect(tool_responses(ws).size).to eq(1)
      expect(res.tool_calls_count).to eq(1)
    end

    it 'dedupes a repeated toolCall id' do
      tc = { toolCall: { id: 'call_9', name: 'get_weather', argumentsJson: '{"city":"Oslo"}' } }
      conv, ws = build([tc, tc, text_done, idle])
      conv.chat('x')
      expect(calls).to eq(['Oslo'])
      expect(tool_responses(ws).size).to eq(1)
    end
  end

  describe 'tool error reporting (drift #11)' do
    it 'reports unknown tools via toolResponse.errorMessage' do
      conv, ws = build([{ toolCall: { id: 'c2', name: 'nope', argumentsJson: '{}' } }, text_done, idle])
      conv.chat('x')
      resp = tool_responses(ws).first[:toolResponse]
      expect(resp[:id]).to eq('c2')
      expect(resp[:errorMessage]).to match(/nope/)
      expect(resp).not_to have_key(:responseJson)
    end

    it 'always answers, even when the tool raises (no hang)' do
      tool_runner.register(Antigravity::Tool::Dynamic.new('boom', description: 'b') { raise 'kaboom' })
      conv, ws = build([{ toolCall: { id: 'c3', name: 'boom', argumentsJson: '{}' } }, text_done, idle])
      conv.chat('x')
      expect(tool_responses(ws).first[:toolResponse][:errorMessage]).to match(/kaboom/)
    end

    it 'reports policy denials as errorMessage, and does not run the tool' do
      hooks.before_tool_call { |_n, _a| { status: :deny, reason: 'nope by policy' } }
      conv, ws = build([{ toolCall: { id: 'c4', name: 'get_weather', argumentsJson: '{"city":"Rome"}' } }, text_done, idle])
      conv.chat('x')
      expect(calls).to be_empty
      expect(tool_responses(ws).first[:toolResponse][:errorMessage]).to match(/nope by policy/)
    end
  end

  describe 'interactive requests (drifts #2, #3, #13)' do
    it 'answers toolConfirmationRequest once per step (accepted by default)' do
      req = { stepUpdate: { trajectoryId: cid, stepIndex: 5, state: 'STATE_WAITING_FOR_USER', source: 'SOURCE_MODEL',
                            target: 'TARGET_ENVIRONMENT', runCommand: { commandLine: 'ls' }, toolConfirmationRequest: {} } }
      conv, ws = build([req, req, text_done, idle])
      conv.chat('x')
      confs = ws.sent.select { |m| m.key?(:toolConfirmation) }
      expect(confs).to eq([{ toolConfirmation: { trajectoryId: cid, stepIndex: 5, accepted: true } }])
    end

    it 'rejects the confirmation when a before_tool_call hook denies it' do
      hooks.before_tool_call { |name, args| name == 'run_command' && args[:commandLine] == 'rm -rf x' ? :deny : :allow }
      req = { stepUpdate: { trajectoryId: cid, stepIndex: 6, state: 'STATE_WAITING_FOR_USER',
                            runCommand: { commandLine: 'rm -rf x' }, toolConfirmationRequest: {} } }
      conv, ws = build([req, text_done, idle])
      conv.chat('x')
      expect(ws.sent.find { |m| m.key?(:toolConfirmation) }[:toolConfirmation][:accepted]).to be(false)
    end

    it 'cancels questionsRequest instead of hanging' do
      req = { stepUpdate: { trajectoryId: cid, stepIndex: 7, state: 'STATE_WAITING_FOR_USER', questionsRequest: { questions: [] } } }
      conv, ws = build([req, text_done, idle])
      conv.chat('x')
      expect(ws.sent).to include({ questionResponse: { trajectoryId: cid, stepIndex: 7, cancelled: true } })
    end

    it 'answers policyDecisionRequest with NO_MATCH' do
      conv, ws = build([{ policyDecisionRequest: { requestId: 'p1' } }, text_done, idle])
      conv.chat('x')
      expect(ws.sent).to include({ policyDecisionResponse: { requestId: 'p1', outcome: 'POLICY_EVALUATION_OUTCOME_NO_MATCH' } })
    end
  end

  describe 'lifecycle hooks (drift #12: built-in tools are gated too)' do
    def pre_tool(tool, args, id: 'r1', call_id: 'hc1')
      { callHookRequest: { requestId: id, type: 'LIFECYCLE_HOOK_PRE_TOOL',
                           preToolArgs: { toolName: tool, argumentsJson: JSON.generate(args), callId: call_id } } }
    end

    def hook_responses(ws) = ws.sent.select { |m| m.key?(:callHookResponse) }.map { |m| m[:callHookResponse] }

    it 'runs before_tool_call on harness built-ins and replies preToolResult ALLOW/DENY' do
      seen = []
      hooks.before_tool_call do |name, args|
        seen << name
        args[:TargetFile].to_s.end_with?('.env') ? { status: :deny, reason: 'secrets' } : :allow
      end
      conv, ws = build([pre_tool('create_file', { TargetFile: '/w/.env' }, id: 'r1'),
                        pre_tool('view_file', { AbsolutePath: '/w/a.rb' }, id: 'r2', call_id: 'hc2'),
                        text_done, idle])
      conv.chat('x')
      expect(seen).to eq(%w[create_file view_file])
      expect(hook_responses(ws)).to eq([
        { requestId: 'r1', preToolResult: { decision: 'DENY', reason: 'secrets' } },
        { requestId: 'r2', preToolResult: { decision: 'ALLOW' } }
      ])
    end

    it 'gates built-ins through Policy (aliases + file:// URIs)' do
      pol = Antigravity::Policy.define { allow_all; deny :write_file, when: path('.env') }
      hooks.before_tool_call { |n, a| pol.evaluate(n, a) }
      conv, ws = build([pre_tool('create_file', { TargetFile: 'file:///w/.env' }), text_done, idle])
      conv.chat('x')
      expect(hook_responses(ws).first[:preToolResult][:decision]).to eq('DENY')
    end

    it 'does not re-run pre-tool hooks for a custom tool already decided via the hook' do
      n = 0
      hooks.before_tool_call { |_name, _args| n += 1; :allow }
      conv, = build([pre_tool('get_weather', { city: 'Rome' }, call_id: 'call_1'),
                     { toolCall: { id: 'call_1', name: 'get_weather', argumentsJson: '{"city":"Rome"}' } },
                     text_done, idle])
      conv.chat('x')
      expect(n).to eq(1)
      expect(calls).to eq(['Rome'])
    end

    it 'replies emptyResult to other hook types, and errorMessage when a hook raises' do
      hooks.before_tool_call { |_n, _a| raise 'hook bug' }
      conv, ws = build([{ callHookRequest: { requestId: 'r9', type: 'LIFECYCLE_HOOK_POST_TURN', postTurnArgs: {} } },
                        pre_tool('view_file', {}, id: 'r10'), text_done, idle])
      conv.chat('x')
      expect(hook_responses(ws)).to eq([
        { requestId: 'r9', emptyResult: {} },
        { requestId: 'r10', errorMessage: 'before_tool_call hook raised RuntimeError: hook bug' }
      ])
    end
  end

  describe 'usage accounting (drift #7)' do
    def usage(total) = { usageUpdate: { total: { promptTokenCount: total.to_s, totalTokenCount: total.to_s } } }

    it 'treats usageUpdate.total as cumulative (replace, not add) and computes per-turn deltas' do
      conv, = build([usage(1593), text_done, usage(3402), idle])
      r1 = conv.chat('one')
      expect(r1.usage[:total_token_count]).to eq(3402)
      expect(conv.total_usage[:total_token_count]).to eq(3402)

      conv.instance_variable_get(:@ws).instance_variable_set(:@messages, [usage(4000), text_done('2'), usage(5000), idle])
      r2 = conv.chat('two')
      expect(r2.usage[:total_token_count]).to eq(1598)
      expect(conv.total_usage[:total_token_count]).to eq(5000)
    end
  end

  describe 'turn completion (drift #8)' do
    it 'ignores FULLY_IDLE from subagent trajectories' do
      conv, = build([
        { stepUpdate: { trajectoryId: 'sub-1', stepIndex: 0, state: 'STATE_ACTIVE', source: 'SOURCE_MODEL', target: 'TARGET_ENVIRONMENT' } },
        idle('sub-1'),
        text_done('main answer'), idle
      ])
      expect(conv.chat('x').content).to eq('main answer')
    end
  end
end
