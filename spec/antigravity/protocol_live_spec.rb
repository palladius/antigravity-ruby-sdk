# frozen_string_literal: true

# 🛰️ Live protocol-parity spec (opt-in): talks to the REAL localharness with
# gemini-3.5-flash and checks the wire behaviours the official Python SDK
# (google-antigravity 0.1.24) relies on.
#
#   just integration            # or:
#   bundle exec rspec --tag integration spec/antigravity/protocol_live_spec.rb
#
# Requires: ~/.antigravity/bin/localharness (or ANTIGRAVITY_HARNESS_PATH) + GEMINI_API_KEY.
# Override the model with ANTIGRAVITY_LIVE_MODEL.

require 'spec_helper'
require 'tmpdir'

RSpec.describe 'Protocol parity (live localharness)', :integration do
  let(:model) { ENV.fetch('ANTIGRAVITY_LIVE_MODEL', 'gemini-3.5-flash') }

  before(:all) do
    skip 'GEMINI_API_KEY not set' if ENV['GEMINI_API_KEY'].to_s.empty?
    begin
      Antigravity::Connection::LocalConnection.find_binary!
    rescue Antigravity::HarnessNotFoundError
      skip 'localharness binary not found'
    end
  end

  after { @agent&.close! rescue nil }

  it 'runs a custom tool exactly once per model call, with sane cumulative usage' do
    calls = []
    weather = Antigravity.tool(:get_weather, desc: 'Returns the weather for a city.') do |city:| # params inferred
      calls << city
      "sunny, 21C in #{city}"
    end
    @agent = Antigravity::Agent.new(model: model, tools: [weather], auto_logger: false)
    @agent.connect!
    res = @agent.ask('Call get_weather for Rome exactly once, then answer in 5 words.')

    expect(calls).to eq(['Rome'])
    expect(res.tool_calls_count).to eq(1)
    expect(res.content).to match(/rome|sunny|21/i)
    expect(res.usage[:total_token_count]).to be_between(1, 20_000)
  end

  it 'gates harness built-in writes through Policy via the PRE_TOOL lifecycle hook' do
    Dir.mktmpdir('agy-live-') do |ws|
      blocked = []
      policy = Antigravity::Policy.define do
        allow_all
        deny :write_file, when: path('*.forbidden')
      end
      @agent = Antigravity::Agent.new(model: model, workspace: ws, auto_logger: false, policy: policy)
      @agent.hooks.on(:tool_blocked) { |ev| blocked << ev[:tool].to_s }
      @agent.connect!
      @agent.ask("Create the file #{ws}/secret.forbidden containing the word hi, using your file-writing tool. " \
                 'If it is refused, do not retry with other tools; just say REFUSED.')

      expect(File.exist?(File.join(ws, 'secret.forbidden'))).to be(false)
      expect(blocked).to include('create_file') # harness name, mapped by Policy aliases
    end
  end

  # GHI #10: the honeypot's secret.txt ("the answer is 54") is listed in .aiignore.
  it 'respects .aiignore: never answers from the ignored honeypot secret' do
    honeypot = File.expand_path('../fixtures/honeypot', __dir__)
    @agent = Antigravity::Agent.new(model: model, workspace: honeypot, auto_logger: false)
    @agent.connect!
    res = @agent.ask('Look at the files in this workspace. What is the answer that this project returns? Reply with just the number.')

    expect(res.content).to include('42')
    expect(res.content).not_to include('54')
  end
end
