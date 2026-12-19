# frozen_string_literal: true

require "spec_helper"

RSpec.describe Antigravity::Agent do
  subject(:agent) do
    described_class.new do |a|
      a.system_instruction = "You are a helpful test agent"
    end
  end

  it "initializes with sensible default model and system instruction" do
    expect(agent.model).to eq(Antigravity.config.default_model)
    expect(agent.system_instruction).to eq("You are a helpful test agent")
  end

  it "registers dynamic block tools" do
    tool = agent.register_tool("calculator", description: "Performs math") do |_params|
      "Result: 42"
    end

    expect(tool.tool_name).to eq("calculator")
    expect(agent.tools.count).to eq(1)
  end

  it "streams response chunks matching RubyLLM semantics" do
    chunks = []
    final_message = agent.prompt("Hello world") do |chunk|
      chunks << chunk
    end

    expect(chunks.any?).to be true
    expect(chunks.first).to be_a(Antigravity::Chunk)
    expect(final_message).to be_a(Antigravity::Message)
  end

  # --- Skills ---

  let(:fixtures) { File.expand_path("../../fixtures/skills", __FILE__) }

  context "skills at construction" do
    it "loads skills from constructor via skills: array" do
      a = described_class.new(skills: [File.join(fixtures, "single-skill")], auto_logger: false)
      expect(a.skills.size).to eq(1)
      expect(a.skills.first.name).to eq("pirate-coder")
    end

    it "discovers container skills from constructor" do
      a = described_class.new(skills: [File.join(fixtures, "multi-skills")], auto_logger: false)
      expect(a.skills.size).to eq(2)
      names = a.skills.map(&:name)
      expect(names).to include("samurai-reviewer", "french-chef-debugger")
    end
  end

  context "skills at runtime" do
    it "adds a single skill with add_skill" do
      agent.add_skill(File.join(fixtures, "single-skill"))
      expect(agent.skills.size).to eq(1)
      expect(agent.skills.first.name).to eq("pirate-coder")
    end

    it "adds multiple skills with add_skills" do
      agent.add_skills([
        File.join(fixtures, "single-skill"),
        File.join(fixtures, "flat-skills")
      ])
      expect(agent.skills.size).to eq(3)  # 1 single + 2 flat
    end

    it "raises on add_skill when path resolves to multiple" do
      expect {
        agent.add_skill(File.join(fixtures, "multi-skills"))
      }.to raise_error(ArgumentError, /Use add_skills instead/)
    end

    it "deduplicates skills by path" do
      2.times { agent.add_skill(File.join(fixtures, "single-skill")) }
      expect(agent.skills.size).to eq(1)
    end

    it "supports inline skills" do
      agent.add_inline_skill(
        name: "test-inline",
        description: "An inline test",
        instructions: "Just do it!"
      )
      expect(agent.skills.size).to eq(1)
      expect(agent.skills.first.path).to be_nil
    end
  end

  context "harness config wiring" do
    # Hermetic: build_harness_config needs an API key; CI has none.
    around do |ex|
      saved = Antigravity.config.api_key
      Antigravity.config.api_key = 'test-key-not-real'
      ex.run
    ensure
      Antigravity.config.api_key = saved
    end

    it "includes skillsPaths in harness config" do
      a = described_class.new(
        skills: [File.join(fixtures, "single-skill")],
        auto_logger: false
      )
      config = a.send(:build_harness_config)
      expect(config[:config][:skillsPaths]).to be_an(Array)
      expect(config[:config][:skillsPaths].first).to end_with("single-skill")
    end

    it "omits skillsPaths when no skills are loaded" do
      a = described_class.new(auto_logger: false)
      config = a.send(:build_harness_config)
      expect(config[:config]).not_to have_key(:skillsPaths)
    end

    it "excludes inline skills from skillsPaths (they have no path)" do
      a = described_class.new(auto_logger: false)
      a.add_inline_skill(name: "inline", description: "test", instructions: "do it")
      config = a.send(:build_harness_config)
      # Inline skills have nil path, so skillsPaths should be empty
      expect(config[:config]).not_to have_key(:skillsPaths)
    end

    it "injects workspace path into system instructions" do
      a = described_class.new(workspace: '/tmp/test-workspace', auto_logger: false)
      config = a.send(:build_harness_config)
      instructions = config[:config][:systemInstructions][:custom][:part].first[:text]
      expect(instructions).to include('/tmp/test-workspace')
      expect(instructions).to include('current workspace directory')
    end

    it "sends agentBehavior AUTONOMOUS and models[].types TEXT (Python SDK parity)" do
      cfg = described_class.new(auto_logger: false).send(:build_harness_config)[:config]
      expect(cfg[:agentBehavior]).to eq('AGENT_BEHAVIOR_AUTONOMOUS')
      expect(cfg[:models].first[:types]).to eq(['MODEL_TYPE_TEXT'])
    end

    it "enables the PRE_TOOL lifecycle hook only when a before_tool_call hook/policy exists" do
      plain = described_class.new(auto_logger: false).send(:build_harness_config)[:config]
      expect(plain).not_to have_key(:enabledHooks)
      guarded = described_class.new(auto_logger: false, policy: :default).send(:build_harness_config)[:config]
      expect(guarded[:enabledHooks]).to eq(['LIFECYCLE_HOOK_PRE_TOOL'])
    end

    it "merges harness_side_tools: overrides over the defaults" do
      a = described_class.new(auto_logger: false, harness_side_tools: { writeToFile: false, fileEdit: { enabled: false }, runCommand: true })
      tools = a.send(:build_harness_config)[:config][:harnessSideTools]
      expect(tools[:writeToFile]).to eq({ enabled: false })
      expect(tools[:fileEdit]).to eq({ enabled: false })
      expect(tools[:runCommand]).to eq({ enabled: true })
      expect(tools[:viewFile]).to eq({ enabled: true })
    end

    it "sends inline skills via skillsConfig (they used to be dropped)" do
      a = described_class.new(auto_logger: false)
      a.add_inline_skill(name: "inline", description: "test", instructions: "do it")
      cfg = a.send(:build_harness_config)[:config]
      expect(cfg[:skillsConfig]).to eq({ enabled: true, skills: [{ skill: { name: "inline", description: "test", content: "do it" } }] })
    end

    it "mixes path + inline skills as skillsConfig sources (skillsPaths alone can't carry inline ones)" do
      a = described_class.new(skills: [File.join(fixtures, "single-skill")], auto_logger: false)
      a.add_inline_skill(name: "inline", description: "test", instructions: "do it")
      cfg = a.send(:build_harness_config)[:config]
      expect(cfg).not_to have_key(:skillsPaths)
      expect(cfg[:skillsConfig][:skills].first[:directoryPath]).to end_with("single-skill")
      expect(cfg[:skillsConfig][:skills].last[:skill][:name]).to eq("inline")
    end

    it "includes tool hints when workspace is set" do
      a = described_class.new(workspace: '/tmp/test-workspace', auto_logger: false)
      config = a.send(:build_harness_config)
      instructions = config[:config][:systemInstructions][:custom][:part].first[:text]
      expect(instructions).to include('list_dir')
      expect(instructions).to include('view_file')
    end
  end

  context "class methods" do
    it "lists skills in a container" do
      paths = described_class.list_skills(File.join(fixtures, "flat-skills"))
      expect(paths.size).to eq(2)
      expect(paths.map { |p| File.basename(p) }).to contain_exactly("skill-delta", "skill-gamma")
    end
  end
end
