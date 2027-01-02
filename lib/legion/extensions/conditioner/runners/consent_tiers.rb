# frozen_string_literal: true

require 'legion/extensions/conditioner/helpers/condition'
require 'legion/transport/task/protocol'

module Legion
  module Extensions
    module Conditioner
      module Runners
        module ConsentTiers
          TIERS = Legion::Extensions::Conditioner::DEFAULT_CONSENT_TIERS

          include Legion::Extensions::Helpers::Lex
          include Legion::Transport::Task::Protocol::Helper

          def evaluate(conditions:, tier: nil, **payload)
            condition = Legion::Extensions::Conditioner::Condition.new(conditions: conditions, values: payload.merge(tier: tier))
            condition.validate_configuration!
            tiers = settings.fetch(:consent_tiers)
            unless tiers.is_a?(Array) && !tiers.empty? && tiers.all? { |value| value.is_a?(String) && !value.empty? }
              raise Legion::Extensions::Conditioner::ConfigurationError, 'consent_tiers must be a nonempty Array of tier names'
            end

            granted_tier = (tiers.include?(tier.to_s) ? tier.to_s : tiers.first) if condition.valid?
            log.debug '[conditioner] evaluate decision evaluated'
            status = task_status(name: condition.valid? ? :completed : :conditioner_failed)
            { success: true, valid: condition.valid?, tier: granted_tier, status: status }
          rescue Legion::Extensions::Conditioner::ConfigurationError => e
            handle_exception(e, level: :warn, operation: :evaluate, task_id: payload[:task_id])
            status = task_status(name: :conditioner_exception)
            { success: false, valid: false, status: status, error: e.message }
          end
        end
      end
    end
  end
end
