# frozen_string_literal: true

require 'legion/json'
require 'legion/json/helper'
require 'legion/logging'
require 'legion/extensions/conditioner'
require 'legion/extensions/conditioner/configuration_error'
require 'legion/extensions/conditioner/helpers/comparator'

module Legion
  module Extensions
    module Conditioner
      class Condition
        include Legion::Logging::Helper
        include Legion::JSON::Helper

        BINARY_OPS = %w[equal not_equal greater_than less_than greater_or_equal less_or_equal between contains starts_with ends_with matches in_set not_in_set
                        size_equal].freeze
        UNARY_OPS = %w[nil not_nil is_false is_true is_string is_array is_integer empty not_empty].freeze
        UNARY_METHOD_MAP = {
          'is_false' => :false?, 'is_true' => :true?,
          'is_string' => :string?, 'is_array' => :array?, 'is_integer' => :integer?,
          'empty' => :empty?, 'not_empty' => :not_empty?
        }.freeze

        def initialize(options = {}, **keywords)
          raise Legion::Extensions::Conditioner::ConfigurationError, 'options must be a Hash' unless options.is_a?(Hash)

          input = options.transform_keys { |key| key.to_s.to_sym }.merge(keywords)
          @values = input[:values]
          @conditions = input[:conditions]
          @conditions = json_load(@conditions) if @conditions.is_a?(String)
          validate_vars
          @operators = Legion::Extensions::Conditioner.settings.fetch(:allowed_operators)
          unless @operators.is_a?(Hash) && @operators.all? do |name, enabled|
                   (BINARY_OPS.include?(name.to_s) || UNARY_OPS.include?(name.to_s)) && [true, false].include?(enabled)
                 end
            raise Legion::Extensions::Conditioner::ConfigurationError, 'allowed_operators must map supported operator names to true or false'
          end

          @operators = @operators.transform_keys(&:to_s)

          @explanation = explain_test
        rescue Legion::JSON::ParseError, RegexpError, Legion::Extensions::Conditioner::ConfigurationError => e
          handle_exception(e, level: :error, operation: :evaluate_condition, handled: false)
          raise if e.is_a?(Legion::Extensions::Conditioner::ConfigurationError)

          raise Legion::Extensions::Conditioner::ConfigurationError, "Invalid condition: #{e.message}"
        end

        def valid?
          @explanation[:valid]
        end

        def explain
          @explanation
        end

        def to_dotted_hash(source, target = {}, namespace = nil)
          prefix = "#{namespace}." if namespace
          case source
          when Hash
            source.each do |key, value|
              to_dotted_hash(value, target, "#{prefix}#{key}")
            end
          when Array
            source.each_with_index do |value, index|
              to_dotted_hash(value, target, "#{prefix}#{index}")
            end
          else
            target[namespace] = source
          end
          target
        end

        def validate_vars
          raise Legion::Extensions::Conditioner::ConfigurationError, 'values must be a Hash' unless @values.is_a?(Hash)
          raise Legion::Extensions::Conditioner::ConfigurationError, 'condition group must be a Hash' unless @conditions.is_a?(Hash)
        end

        def validate_test(conditions = @conditions)
          explain_test(conditions).fetch(:valid)
        end

        def evaluate_rule(rule)
          condition_evaluate_rule(rule: rule).fetch(:result)
        end

        def explain_test(conditions = @conditions)
          raise Legion::Extensions::Conditioner::ConfigurationError, 'condition group must be a Hash' unless conditions.is_a?(Hash)

          conditions = conditions.transform_keys { |key| key.to_s.to_sym }
          group = conditions.keys.first
          unless conditions.size == 1 && %i[all any].include?(group) && conditions[group].is_a?(Array)
            raise Legion::Extensions::Conditioner::ConfigurationError, 'condition group must contain exactly one all or any Array'
          end

          rules = conditions[group].map { |rule| explain_rule(rule) }
          valid = group == :all ? rules.all? { |rule| rule[:result] } : rules.any? { |rule| rule[:result] }
          { valid: valid, group: group, rules: rules }
        end

        def explain_rule(rule)
          explanation = condition_evaluate_rule(rule: rule)
          explanation.merge(result: ![false, nil].include?(explanation[:result]))
        end

        private

        def condition_evaluate_rule(rule:, **)
          raise Legion::Extensions::Conditioner::ConfigurationError, 'condition rule must be a Hash' unless rule.is_a?(Hash)

          rule = rule.transform_keys { |key| key.to_s.to_sym }
          if rule.key?(:all) || rule.key?(:any)
            nested = explain_test(rule)
            return { group: nested[:group], rules: nested[:rules], result: nested[:valid] }
          end

          condition_validate_rule(rule: rule)
          actual = condition_fact_value(fact: rule[:fact])
          condition_validate_comparison(rule: rule, actual: actual)
          arguments = { fact: rule[:fact], values: { rule[:fact] => actual } }
          arguments[:value] = rule[:value] if BINARY_OPS.include?(rule[:operator])
          method = UNARY_METHOD_MAP.fetch(rule[:operator]) { :"#{rule[:operator]}?" }
          comparison = Legion::Extensions::Conditioner::Comparator.public_send(method, **arguments)
          explanation = { fact: rule[:fact], operator: rule[:operator], actual: actual, result: comparison }
          explanation[:value] = rule[:value] if rule.key?(:value)
          explanation
        end

        def condition_validate_rule(rule:, **)
          unless (rule.keys - %i[fact operator value]).empty? && rule[:fact].is_a?(String) && !rule[:fact].empty?
            raise Legion::Extensions::Conditioner::ConfigurationError, 'rule requires a nonempty fact path and only fact, operator, value keys'
          end

          operator = rule[:operator]
          unless @operators[operator] == true
            raise Legion::Extensions::Conditioner::ConfigurationError, "Unknown or disabled condition operator: #{operator.inspect}"
          end
          if BINARY_OPS.include?(operator) && !rule.key?(:value)
            raise Legion::Extensions::Conditioner::ConfigurationError, "Operator #{operator} requires value"
          end
          if UNARY_OPS.include?(operator) && rule.key?(:value)
            raise Legion::Extensions::Conditioner::ConfigurationError, "Operator #{operator} does not accept value"
          end
          if operator == 'matches' && !rule[:value].is_a?(String) && !rule[:value].is_a?(Regexp)
            raise Legion::Extensions::Conditioner::ConfigurationError, 'matches requires a pattern'
          end
          return unless operator == 'between' && (!rule[:value].is_a?(Array) || rule[:value].size != 2)

          raise Legion::Extensions::Conditioner::ConfigurationError, 'between requires a two-element value Array'
        end

        def condition_validate_comparison(rule:, actual:, **)
          operator = rule[:operator]
          return unless %w[greater_than less_than greater_or_equal less_or_equal between].include?(operator)

          bounds = operator == 'between' ? rule[:value] : [rule[:value]]
          return if actual.is_a?(Comparable) && bounds.all? { |bound| !(actual <=> bound).nil? }

          raise Legion::Extensions::Conditioner::ConfigurationError, "Operator #{operator} requires comparable values"
        end

        def condition_fact_value(fact:, **)
          return @values[fact] if @values.key?(fact)

          fact.split('.').reduce(@values) do |value, segment|
            case value
            when Hash
              value.key?(segment) ? value[segment] : value[segment.to_sym]
            when Array
              break nil unless segment.match?(/\A\d+\z/)

              value[segment.to_i]
            else
              break nil
            end
          end
        end
      end
    end
  end
end
