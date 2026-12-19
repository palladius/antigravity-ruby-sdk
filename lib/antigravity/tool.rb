# frozen_string_literal: true

module Antigravity
  class Tool < Base
    # Ruby-ish type names -> JSON Schema types (the harness rejects e.g. "float").
    JSON_TYPES = {
      'str' => 'string', 'string' => 'string', 'symbol' => 'string',
      'int' => 'integer', 'integer' => 'integer',
      'float' => 'number', 'number' => 'number', 'numeric' => 'number', 'decimal' => 'number',
      'bool' => 'boolean', 'boolean' => 'boolean',
      'array' => 'array', 'list' => 'array',
      'hash' => 'object', 'object' => 'object', 'dict' => 'object'
    }.freeze

    # @return [Hash] JSON Schema property for a param spec
    def self.json_property(type, description = '')
      json_type = JSON_TYPES.fetch(type.to_s.downcase, type.to_s)
      prop = { type: json_type, description: description.to_s }
      prop[:items] = { type: 'string' } if json_type == 'array'
      prop
    end

    class << self
      def inherited(subclass)
        super
        subclass.extend(ClassMethods)
      end

      # Factory method: define a tool inline with a block.
      #   Tool.define(:name, desc: '...', params: { city: { type: :string } }) { |city:| ... }
      def define(name, desc: '', params: {}, &block)
        Dynamic.new(name, description: desc, params: params, &block)
      end
    end

    module ClassMethods
      def name(val = nil, desc: nil)
        if val
          @tool_name = val.to_s
          @tool_description = desc if desc
        end
        @tool_name || self.name&.split("::")&.last&.gsub(/(.)([A-Z])/, '\1_\2')&.downcase || "custom_tool"
      end
      alias tool_name name

      def desc(val = nil)
        @tool_description = val if val
        @tool_description || ""
      end
      alias tool_description desc

      def param(name, type: :string, description: "", required: true)
        @parameters ||= {}
        @parameters[name.to_sym] = {
          type: type.to_s,
          description: description,
          required: required
        }
      end

      def parameters
        @parameters || {}
      end

      def to_json_schema
        properties = {}
        required_params = []

        parameters.each do |param_name, spec|
          properties[param_name] = Tool.json_property(spec[:type], spec[:description])
          required_params << param_name.to_s if spec[:required]
        end

        {
          name: name,
          description: desc,
          parameters: {
            type: "object",
            properties: properties,
            required: required_params
          }
        }
      end
    end

    def tool_name
      self.class.name
    end

    def to_json_schema
      self.class.to_json_schema
    end

    # Factory for dynamic Proc-based tools
    class Dynamic < Tool
      attr_reader :block, :params

      def initialize(name, description: '', params: {}, &block)
        super()
        @dynamic_name = name.to_s
        @dynamic_description = description
        @block = block
        @params = normalize_params(params.nil? || params.empty? ? infer_params(block) : params)
      end

      def tool_name
        @dynamic_name
      end

      def call(params = nil, **kwargs)
        return nil unless @block

        if params && kwargs.empty?
          # Old-style: tool.call({key: value})
          @block.call(params)
        else
          # New-style: tool.call(key: value)
          @block.call(**kwargs)
        end
      end

      def to_json_schema
        properties = {}
        required_params = []

        @params.each do |param_name, spec|
          properties[param_name] = Tool.json_property(spec[:type] || :string, spec[:description] || spec[:desc] || '')
          required_params << param_name.to_s unless spec[:required] == false
        end

        {
          name: @dynamic_name,
          description: @dynamic_description,
          parameters: {
            type: 'object',
            properties: properties,
            required: required_params
          }
        }
      end

      private

      # `{ city: :string }` shorthand -> `{ city: { type: :string } }`
      def normalize_params(params)
        params.to_h { |k, v| [k.to_sym, v.is_a?(Hash) ? v : { type: v }] }
      end

      # `{ |city:, unit: 'C'| }` -> city (required) + unit (optional), as strings.
      # Without this, the documented one-liner declared no parameters and the
      # model called the tool with `{}`.
      def infer_params(block)
        return {} unless block

        block.parameters.each_with_object({}) do |(kind, name), acc|
          acc[name] = { type: :string, required: kind == :keyreq } if %i[keyreq key].include?(kind)
        end
      end
    end
  end
end
