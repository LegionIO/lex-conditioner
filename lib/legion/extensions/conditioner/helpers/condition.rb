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
          @values = to_dotted_hash(@values)
          @operators = Legion::Extensions::Conditioner.settings.fetch(:allowed_operators)
          unless @operators.is_a?(Hash) && @operators.all? do |name, enabled|
                   (BINARY_OPS.include?(name.to_s) || UNARY_OPS.include?(name.to_s)) && [true, false].include?(enabled)
                 end
            raise Legion::Extensions::Conditioner::ConfigurationError, 'allowed_operators must map supported operator names to true or false'
          end

          @operators = @operators.transform_keys(&:to_s)
          validate_controls(conditions: @conditions)
        end

        def valid?
          if @valid.nil?
            evaluation = group_evaluation(conditions: @conditions)
            @valid = evaluate(evaluation)
            @decision_trace = trace_evaluation(evaluation).merge(valid: @valid)
          end
          @valid
        end

        def explain
          @explain ||= explain_evaluation(group_evaluation(conditions: @conditions))
        end

        # One operation can request both views without sharing mutable
        # calculation state across separate explicit public calls.
        def result(**)
          evaluation = group_evaluation(conditions: @conditions)
          verdict = evaluate(evaluation)
          { valid: verdict, explanation: explain_evaluation(evaluation) }
        end

        def to_dotted_hash(source, target = {}, namespace = nil)
          prefix = "#{namespace}." if namespace
          case source
          when Hash
            source.each { |key, value| to_dotted_hash(value, target, "#{prefix}#{key}") }
          when Array
            source.each_with_index { |value, index| to_dotted_hash(value, target, "#{prefix}#{index}") }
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
          evaluate(group_evaluation(conditions: conditions))
        end

        def evaluate_rule(rule)
          evaluate({ rule: rule })
        end

        def explain_test(conditions = @conditions)
          explain_evaluation(group_evaluation(conditions: conditions))
        end

        def explain_rule(rule)
          explain_evaluation({ rule: rule })
        end

        # A decision-only receipt must not evaluate branches that valid? skipped.
        def decision_trace
          valid?
          @decision_trace
        end

        private

        def group_evaluation(conditions:)
          raise Legion::Extensions::Conditioner::ConfigurationError, 'condition group must be a Hash' unless conditions.is_a?(Hash)

          conditions = conditions.transform_keys { |key| key.to_s.to_sym }
          group = conditions.keys.first
          unless conditions.size == 1 && %i[all any].include?(group) && conditions[group].is_a?(Array)
            raise Legion::Extensions::Conditioner::ConfigurationError, 'condition group must contain exactly one all or any Array'
          end

          { group: group, rules: conditions.fetch(group), children: {} }
        end

        # Retain configuration/schema rejections without executing predicates.
        # Non-Hash malformed branches retain their error when a public view visits them.
        def validate_controls(conditions:)
          evaluation = group_evaluation(conditions: conditions)
          evaluation.fetch(:rules).each do |rule|
            next unless rule.is_a?(Hash)

            rule = rule.transform_keys { |key| key.to_s.to_sym }
            if rule.key?(:all) || rule.key?(:any)
              validate_controls(conditions: rule)
            else
              condition_validate_rule(rule: rule)
            end
          end
        end

        def child_evaluation(evaluation:, index:)
          evaluation.fetch(:children)[index] ||= { rule: evaluation.fetch(:rules).fetch(index) }
        end

        def prepare_rule(evaluation:)
          return if evaluation.key?(:prepared)

          rule = evaluation.fetch(:rule)
          # Use the published native operations: reached nil/String/Array rules
          # retain their real NoMethodError/TypeError rather than a fallback.
          nested = rule.include?(:all) || rule.include?(:any)
          rule[:operator] unless rule.is_a?(Hash)
          raise Legion::Extensions::Conditioner::ConfigurationError, 'condition rule must be a Hash' unless rule.is_a?(Hash)

          rule = rule.transform_keys { |key| key.to_s.to_sym }
          evaluation[:rule] = rule
          if nested || rule.key?(:all) || rule.key?(:any)
            evaluation[:nested] = group_evaluation(conditions: rule)
          else
            condition_validate_rule(rule: rule)
            evaluation[:actual] = @values[rule[:fact]]
          end
          evaluation[:prepared] = true
        end

        def evaluate(evaluation)
          return evaluation[:result] if evaluation.key?(:result)

          if evaluation.key?(:group)
            result = evaluation[:group] == :all
            evaluation.fetch(:rules).each_index do |index|
              value = evaluate(child_evaluation(evaluation: evaluation, index: index))
              if evaluation[:group] == :any && value == true
                result = true
                break
              elsif evaluation[:group] == :all && value == false
                result = false
                break
              end
            end
          else
            prepare_rule(evaluation: evaluation)
            result = if evaluation.key?(:nested)
                       evaluate(evaluation.fetch(:nested))
                     else
                       rule = evaluation.fetch(:rule)
                       arguments = { fact: rule[:fact], values: { rule[:fact] => evaluation[:actual] } }
                       arguments[:value] = rule[:value] if BINARY_OPS.include?(rule[:operator])
                       method = UNARY_METHOD_MAP.fetch(rule[:operator]) { :"#{rule[:operator]}?" }
                       Legion::Extensions::Conditioner::Comparator.public_send(method, **arguments)
                     end
          end
          evaluation[:result] = result
        end

        def explain_evaluation(evaluation)
          return evaluation[:explanation] if evaluation.key?(:explanation)

          if evaluation.key?(:group)
            rules = evaluation.fetch(:rules).each_index.map do |index|
              explain_evaluation(child_evaluation(evaluation: evaluation, index: index))
            end
            # Published diagnostics use Ruby truthiness; the authoritative
            # decision above deliberately retains its strict Boolean fold.
            valid = evaluation[:group] == :all ? rules.all? { |rule| rule[:result] } : rules.any? { |rule| rule[:result] }
            explanation = { valid: valid, group: evaluation[:group], rules: rules }
          else
            prepare_rule(evaluation: evaluation)
            if evaluation.key?(:nested)
              nested = explain_evaluation(evaluation.fetch(:nested))
              explanation = { group: nested[:group], rules: nested[:rules], result: nested[:valid] }
            else
              rule = evaluation.fetch(:rule)
              explanation = { fact: rule[:fact], operator: rule[:operator], result: evaluate(evaluation) }
              explanation[:value] = rule[:value] if rule.key?(:value)
              explanation[:actual] = evaluation[:actual]
            end
          end
          evaluation[:explanation] = explanation
        end

        def trace_evaluation(evaluation)
          if evaluation.key?(:group)
            rules = evaluation.fetch(:children).sort_by(&:first).filter_map do |_, child|
              trace_evaluation(child) if child.key?(:result)
            end
            { group: evaluation[:group], rules: rules, clauses: evaluation.fetch(:rules).size, visited_clauses: rules.size }
          elsif evaluation.key?(:nested)
            trace_evaluation(evaluation.fetch(:nested)).merge(result: evaluation[:result])
          else
            rule = evaluation.fetch(:rule)
            result = { fact: rule[:fact], operator: rule[:operator], result: evaluation[:result], actual: evaluation[:actual] }
            result[:value] = rule[:value] if rule.key?(:value)
            result
          end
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
      end
    end
  end
end
