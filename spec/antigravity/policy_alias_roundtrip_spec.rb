# frozen_string_literal: true

require 'spec_helper'

RSpec.describe Antigravity::Policy, 'aliases & DSL round-trip' do
  it 'resolves tool aliases on both the rule and the evaluated call' do
    pol = described_class.define { allow :read_file }
    expect(pol.evaluate(:read_file)[:status]).to eq(:allow)
    expect(pol.evaluate(:view_file)[:status]).to eq(:allow)
    pol2 = described_class.define { allow :view_file }
    expect(pol2.evaluate(:read_file)[:status]).to eq(:allow)
  end

  it 'maps harness PRE_TOOL names (create_file, edit_file, list_directory, ...) onto rules' do
    pol = described_class.define do
      allow_all
      deny :write_file, when: path('/etc/*')
      deny :edit, when: path('*.lock')
      deny :list_dir
    end
    expect(pol.evaluate('create_file', { TargetFile: 'file:///etc/hosts' })[:status]).to eq(:deny)
    expect(pol.evaluate('edit_file', { TargetFile: '/w/Gemfile.lock' })[:status]).to eq(:deny)
    expect(pol.evaluate('replace_file_content', { TargetFile: '/w/Gemfile.lock' })[:status]).to eq(:deny)
    expect(pol.evaluate('list_directory', { DirectoryPath: '/w' })[:status]).to eq(:deny)
    expect(pol.evaluate('create_file', { TargetFile: 'file:///w/ok.rb' })[:status]).to eq(:allow)
  end

  it 'passes the original tool name to confirm handlers' do
    seen = nil
    pol = described_class.define { confirm(:create_file) { |ctx| seen = ctx[:name] } }
    pol.evaluate(:create_file, {})
    expect(seen).to eq(:create_file)
  end

  it 'expands ~ in path globs and in path arguments' do
    pol = described_class.define { deny_all; allow :read_file, when: paths('~/notes/*') }
    expect(pol.evaluate(:view_file, { 'AbsolutePath' => File.join(Dir.home, 'notes/a.md') })[:status]).to eq(:allow)
    expect(pol.evaluate(:view_file, { path: '~/notes/b.md' })[:status]).to eq(:allow)
    expect(pol.evaluate(:view_file, { path: '/etc/passwd' })[:status]).to eq(:deny)
  end

  it 'accepts arrays in cmd/path (no silent never-match)' do
    pol = described_class.define { allow_all; deny :run_command, when: cmd(%w[sudo shutdown]) }
    expect(pol.evaluate(:run_command, { command_line: 'sudo ls' })[:status]).to eq(:deny)
  end

  it 'round-trips through to_ruby_dsl + eval' do
    pol = described_class.define do
      deny_all
      allow :read_file, when: paths('docs/*', '~/git/x')
      deny :write_file, when: path('.env')
      allow :run_command, when: cmds("it's", 'just test')
    end
    code = pol.to_ruby_dsl
    expect(code).to include('deny_all')
    copy = eval(code) # rubocop:disable Security/Eval
    expect(copy.evaluate(:read_file, { path: 'docs/a.md' })[:status]).to eq(:allow)
    expect(copy.evaluate(:write_file, { path: '.env' })[:status]).to eq(:deny)
    expect(copy.evaluate(:run_command, { command_line: "it's ok" })[:status]).to eq(:allow)
    expect(copy.evaluate(:run_command, { command_line: 'make' })[:status]).to eq(:deny)
  end

  it 'comments out non-serializable lambdas instead of emitting broken code' do
    pol = described_class.define { allow :run_command, when: ->(**) { true } }
    expect(pol.to_ruby_dsl).to include('# allow :run_command, when: <custom lambda>')
  end

  describe '.riccardo' do
    let(:pol) { described_class.preset(:riccardo) }

    it 'protects ~/.ssh and confirms destructive git (fail-closed)' do
      expect(pol.evaluate(:read_file, { path: '~/.ssh/id_ed25519' })[:status]).to eq(:deny)
      expect(pol.evaluate(:run_command, { command_line: 'git push --force' })[:status]).to eq(:deny)
      expect(pol.evaluate(:run_command, { command_line: 'git status' })[:status]).to eq(:allow)
    end

    it 'asks for unknown tools' do
      asked = false
      pol.on_confirm { asked = true }
      expect(pol.evaluate(:some_mcp_tool, {})[:status]).to eq(:allow)
      expect(asked).to be(true)
    end
  end
end
