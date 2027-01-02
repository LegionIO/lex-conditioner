# frozen_string_literal: true

require 'legion/json'
require 'legion/json/helper'
require 'legion/logging'
require 'legion/settings/helper'
require 'legion/extensions/conditioner'
require 'legion/extensions/conditioner/configuration_error'
require 'legion/extensions/conditioner/helpers/comparator'

module Legion
  module Extensions
    module Conditioner
      class Condition
        include Legion::Logging::Helper
        include Legion::JSON::Helper
        include Legion::Settings::Helper

        BINARY_OPS = %w[equal not_equal greater_than less_than greater_or_equal less_or_equal between contains starts_with ends_with matches in_set not_in_set
                        size_equal].freeze
        UNARY_OPS = %w[nil not_nil is_false is_true is_string is_array is_integer empty not_empty].freeze
        UNARY_METHOD_MAP = {
          'is_false' => :false?, 'is_true' => :true?,
          'is_string' => :string?, 'is_array' => :array?, 'is_integer' => :integer?,
          'empty' => :empty?, 'not_empty' => :not_empty?
        }.freeze

        def segments(**)
          [:conditioner]
        end

        def initialize(options = {}, **keywords)
          raise Legion::Extensions::Conditioner::ConfigurationError, 'options must be a Hash' unless options.is_a?(Hash)

          input = options.transform_keys { |key| key.to_s.to_sym }.merge(keywords)
          @values = input[:values]
          @conditions = input[:conditions]
          log.debug '[conditioner] parsing condition input'
          @conditions = if @conditions.is_a?(String)
                          json_load(@conditions)
                        elsif @conditions.is_a?(Hash)
                          normalize_keys(group: @conditions)
                        else
                          @conditions
                        end
          @values = to_dotted_hash(@values)
          validate_controls(conditions: @conditions)
        end

        def normalize_keys(group:, **)
          group.transform_keys { |key| key.to_s.to_sym }.transform_values do |rules|
            next rules unless rules.is_a?(Array)

            rules.map do |rule|
              next rule unless rule.is_a?(Hash)

              entry = rule.transform_keys { |key| key.to_s.to_sym }
              entry.key?(:all) || entry.key?(:any) ? normalize_keys(group: entry) : entry
            end
          end
        end

        def valid?
          validate_controls(conditions: @conditions)
          if @valid.nil?
            evaluation = group_evaluation(conditions: @conditions)
            @valid = evaluate(evaluation: evaluation)
            @decision = evaluation
          end
          @valid
        end

        def explain
          validate_controls(conditions: @conditions)
          log.debug '[conditioner] full diagnostic view requested'
          @explain ||= explain_evaluation(evaluation: group_evaluation(conditions: @conditions))
        end

        # One operation can request both views without sharing mutable
        # calculation state across separate explicit public calls.
        def result(**)
          validate_controls(conditions: @conditions)
          evaluation = group_evaluation(conditions: @conditions)
          log.debug '[conditioner] decision and diagnostics requested'
          verdict = evaluate(evaluation: evaluation)
          { valid: verdict, explanation: explain_evaluation(evaluation: evaluation) }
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
          validate_controls(conditions: conditions)
          evaluate(evaluation: group_evaluation(conditions: conditions))
        end

        def evaluate_rule(rule)
          validate_controls(conditions: { all: [rule] })
          evaluate(evaluation: { rule: rule })
        end

        def explain_test(conditions = @conditions)
          validate_controls(conditions: conditions)
          explain_evaluation(evaluation: group_evaluation(conditions: conditions))
        end

        def explain_rule(rule)
          validate_controls(conditions: { all: [rule] })
          explain_evaluation(evaluation: { rule: rule })
        end

        # A decision-only receipt must not evaluate branches that valid? skipped.
        def decision_trace
          valid?
          trace_evaluation(evaluation: @decision).merge(valid: @valid)
        end

        def group_evaluation(conditions:, **)
          { groups: conditions, children: {} }
        end

        # Runner configuration is validated before any effect. The public rule
        # traversal retains the original permissive fold and raw leaf results.
        def validate_configuration!(conditions: @conditions, require_objects: false, **)
          unless conditions.is_a?(Hash) && conditions.size == 1 && %i[all any].include?(conditions.keys.first) && conditions.values.first.is_a?(Array)
            raise Legion::Extensions::Conditioner::ConfigurationError, 'condition group must contain exactly one all or any Array'
          end

          conditions.values.first.each do |rule|
            unless rule.is_a?(Hash)
              raise Legion::Extensions::Conditioner::ConfigurationError, 'condition rule must be a Hash' if require_objects

              next
            end

            if rule.key?(:all) || rule.key?(:any)
              validate_configuration!(conditions: rule, require_objects: require_objects)
            else
              condition_validate_rule(rule: rule)
              # Bound dispatch must reject invalid patterns even in clauses the decision skips.
              Regexp.new(rule[:value]) if require_objects && rule[:operator] == 'matches' && rule[:value].is_a?(String)
            end
          end
          self
        end

        def validate_controls(conditions:, **)
          operators = settings[:allowed_operators]
          unless operators.is_a?(Hash) && operators.all? do |name, enabled|
                   (BINARY_OPS.include?(name.to_s) || UNARY_OPS.include?(name.to_s)) && [true, false].include?(enabled)
                 end
            raise Legion::Extensions::Conditioner::ConfigurationError, 'allowed_operators must map supported operator names to true or false'
          end

          return unless conditions.is_a?(Hash)

          conditions.each_value do |rules|
            next unless rules.is_a?(Array)

            rules.grep(Hash).each do |rule|
              if rule.key?(:all) || rule.key?(:any)
                validate_controls(conditions: rule)
              elsif (BINARY_OPS + UNARY_OPS).include?(rule[:operator]) && operators.transform_keys(&:to_s)[rule[:operator]] != true
                raise Legion::Extensions::Conditioner::ConfigurationError, "Condition operator disabled: #{rule[:operator]}"
              end
            end
          end
        end

        def child_evaluation(evaluation:, group:, index:, rule:, **)
          children = evaluation[:children][group] ||= []
          children[index] ||= { rule: rule }
        end

        def prepare_rule(evaluation:, **)
          return if evaluation.key?(:nested) || evaluation.key?(:actual)

          rule = evaluation.fetch(:rule)
          if rule.include?(:all)
            evaluation[:nested] = group_evaluation(conditions: { all: rule[:all] })
          elsif rule.include?(:any)
            evaluation[:nested] = group_evaluation(conditions: { any: rule[:any] })
          else
            evaluation[:actual] = @values[rule[:fact]]
          end
        end

        def evaluate(evaluation:, **)
          return evaluation[:result] if evaluation.key?(:result)
          return evaluate_groups(evaluation: evaluation) if evaluation.key?(:groups)

          prepare_rule(evaluation: evaluation)
          return evaluation[:result] = evaluate(evaluation: evaluation[:nested]) if evaluation.key?(:nested)

          rule = evaluation.fetch(:rule)
          operator = rule[:operator]
          comparator = Legion::Extensions::Conditioner::Comparator
          evaluation[:result] = if BINARY_OPS.include?(operator)
                                  comparator.public_send(:"#{operator}?", rule[:fact], rule[:value], @values)
                                elsif UNARY_OPS.include?(operator)
                                  method = UNARY_METHOD_MAP.fetch(operator) { :"#{operator}?" }
                                  comparator.public_send(method, rule[:fact], @values)
                                end
        end

        def evaluate_groups(evaluation:, **)
          evaluation[:groups].each do |group, rules|
            rules.each_with_index do |rule, index|
              value = evaluate(evaluation: child_evaluation(evaluation: evaluation, group: group, index: index, rule: rule))
              return true if group == :any && value == true
              return false if group == :all && value == false
            end
            return false if group == :any
            return true if group == :all
          end
        end

        def explain_evaluation(evaluation:, **)
          return evaluation[:explanation] if evaluation.key?(:explanation)

          if evaluation.key?(:groups)
            group = evaluation[:groups].keys.first
            rules = evaluation[:groups][group].map.with_index do |rule, index|
              explain_evaluation(evaluation: child_evaluation(evaluation: evaluation, group: group, index: index, rule: rule))
            end
            # Published diagnostics use Ruby truthiness; the authoritative
            # decision above deliberately retains its strict Boolean fold.
            valid = group == :all ? rules.all? { |rule| rule[:result] } : rules.any? { |rule| rule[:result] }
            explanation = { valid: valid, group: group, rules: rules }
          else
            prepare_rule(evaluation: evaluation)
            if evaluation.key?(:nested)
              nested = explain_evaluation(evaluation: evaluation.fetch(:nested))
              explanation = { group: nested[:group], rules: nested[:rules], result: nested[:valid] }
            else
              rule = evaluation.fetch(:rule)
              explanation = { fact: rule[:fact], operator: rule[:operator], result: evaluate(evaluation: evaluation) }
              explanation[:value] = rule[:value] if rule.key?(:value)
              explanation[:actual] = evaluation[:actual]
            end
          end
          evaluation[:explanation] = explanation
        end

        def trace_evaluation(evaluation:, **)
          if evaluation.key?(:groups)
            group, clauses = evaluation[:groups].first
            rules = evaluation[:children].fetch(group, []).map { |child| trace_evaluation(evaluation: child) }
            { group: group, rules: rules, clauses: clauses.size, visited_clauses: rules.size }
          elsif evaluation.key?(:nested)
            trace_evaluation(evaluation: evaluation.fetch(:nested)).merge(result: evaluation[:result])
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
          unless settings[:allowed_operators].transform_keys(&:to_s)[operator] == true
            raise Legion::Extensions::Conditioner::ConfigurationError, "Unknown or disabled condition operator: #{operator.inspect}"
          end

          expects_value = BINARY_OPS.include?(operator)
          if expects_value != rule.key?(:value)
            requirement = expects_value ? 'requires value' : 'does not accept value'
            raise Legion::Extensions::Conditioner::ConfigurationError, "Operator #{operator} #{requirement}"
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
