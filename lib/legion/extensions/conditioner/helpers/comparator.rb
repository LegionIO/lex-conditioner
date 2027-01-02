# frozen_string_literal: true

module Legion
  module Extensions
    module Conditioner
      class Comparator
        def self.equal?(...)
          actual, value = comparison(...)
          actual == value
        end

        def self.not_equal?(...)
          actual, value = comparison(...)
          actual != value
        end

        def self.nil?(...)
          fact_value(...).nil?
        end

        def self.not_nil?(...)
          !fact_value(...).nil?
        end

        def self.false?(...)
          !fact_value(...)
        end

        def self.true?(...)
          fact_value(...)
        end

        def self.array?(...)
          fact_value(...).is_a? Array
        end

        def self.string?(...)
          fact_value(...).is_a? String
        end

        def self.integer?(...)
          fact_value(...).is_a? Integer
        end

        def self.greater_than?(...)
          actual, value = comparison(...)
          actual > value
        end

        def self.less_than?(...)
          actual, value = comparison(...)
          actual < value
        end

        def self.greater_or_equal?(...)
          actual, value = comparison(...)
          actual >= value
        end

        def self.less_or_equal?(...)
          actual, value = comparison(...)
          actual <= value
        end

        def self.between?(...)
          actual, value = comparison(...)
          actual.between?(value[0], value[1])
        end

        def self.contains?(...)
          actual, value = comparison(...)
          actual.to_s.include?(value.to_s)
        end

        def self.starts_with?(...)
          actual, value = comparison(...)
          actual.to_s.start_with?(value.to_s)
        end

        def self.ends_with?(...)
          actual, value = comparison(...)
          actual.to_s.end_with?(value.to_s)
        end

        def self.matches?(...)
          actual, value = comparison(...)
          Regexp.new(value).match?(actual.to_s)
        end

        def self.in_set?(...)
          actual, value = comparison(...)
          Array(value).include?(actual)
        end

        def self.not_in_set?(...)
          actual, value = comparison(...)
          !Array(value).include?(actual)
        end

        def self.empty?(...)
          val = fact_value(...)
          val.nil? || (val.respond_to?(:empty?) && val.empty?)
        end

        def self.not_empty?(...)
          val = fact_value(...)
          !val.nil? && !(val.respond_to?(:empty?) && val.empty?)
        end

        def self.size_equal?(...)
          actual, value = comparison(...)
          actual.respond_to?(:size) && actual.size == value
        end

        # Ruby folds keyword calls into one Hash here. Keep the original positional
        # predicates usable with both explicit and implicit final Hash arguments.
        def self.comparison(*arguments, **keywords)
          arguments << keywords unless keywords.empty?
          fact, value, values = operands(arguments: arguments, keys: %i[fact value values])
          [values[fact], value]
        end

        def self.fact_value(*arguments, **keywords)
          arguments << keywords unless keywords.empty?
          fact, values = operands(arguments: arguments, keys: %i[fact values])
          values[fact]
        end

        def self.operands(arguments:, keys:, **)
          return arguments if arguments.size == keys.size

          raise ArgumentError, "expected #{keys.join(', ')}" unless arguments.size == 1 && arguments.first.is_a?(Hash)

          arguments.first.fetch_values(*keys) { |key| raise ArgumentError, "missing keyword: #{key}" }
        end
      end
    end
  end
end
