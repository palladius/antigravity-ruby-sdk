# frozen_string_literal: true

require 'spec_helper'

RSpec.describe Antigravity::Tool, 'JSON schema' do
  def props(tool) = tool.to_json_schema[:parameters]

  it 'infers parameters from block keywords when params: is omitted (documented one-liner)' do
    t = Antigravity.tool(:weather, desc: 'w') { |city:, unit: 'C'| "#{city}#{unit}" }
    expect(props(t)[:properties].keys).to eq(%i[city unit])
    expect(props(t)[:properties][:city][:type]).to eq('string')
    expect(props(t)[:required]).to eq(['city'])
  end

  it 'accepts the shorthand params: { city: :string, n: :int }' do
    t = Antigravity.tool(:w, params: { city: :string, n: :int }) { |city:, n:| }
    expect(props(t)[:properties][:n][:type]).to eq('integer')
    expect(props(t)[:required]).to eq(%w[city n])
  end

  it 'maps Ruby-ish types to valid JSON Schema types' do
    t = Antigravity.tool(:w, params: { a: { type: :float }, b: { type: :bool }, c: { type: :array }, d: { type: :hash } }) { |**| }
    p = props(t)[:properties]
    expect(p[:a][:type]).to eq('number')
    expect(p[:b][:type]).to eq('boolean')
    expect(p[:c]).to include(type: 'array', items: { type: 'string' })
    expect(p[:d][:type]).to eq('object')
  end

  it 'maps types in class-based tools too' do
    klass = Class.new(Antigravity::Tool) do
      name :counter, desc: 'c'
      param :n, type: :int
    end
    expect(klass.to_json_schema[:parameters][:properties][:n][:type]).to eq('integer')
  end
end
