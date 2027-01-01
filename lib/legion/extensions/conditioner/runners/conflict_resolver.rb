# frozen_string_literal: true

require 'legion/extensions/conditioner/helpers/condition'
require 'legion/transport/task/protocol'

module Legion
  module Extensions
    module Conditioner
      module Runners
        module ConflictResolver
          include Legion::Extensions::Helpers::Lex
          include Legion::Transport::Task::Protocol::Helper

          def resolve(conditions:, competing_conditions: nil, **payload)
            primary = Legion::Extensions::Conditioner::Condition.new(conditions: conditions, values: payload)
            primary.validate_configuration!
            unless primary.valid? || competing_conditions.nil?
              secondary = Legion::Extensions::Conditioner::Condition.new(conditions: competing_conditions, values: payload)
              secondary.validate_configuration!
            end
            selection = if primary.valid?
                          :primary
                        elsif secondary&.valid?
                          :secondary
                        else
                          :none
                        end
            valid = selection != :none
            log.debug '[conditioner] resolve decision evaluated'
            status = task_status(name: valid ? :completed : :conditioner_failed)
            { success: true, valid: valid, resolution: settings.fetch(:resolutions).fetch(selection), status: status }
          rescue Legion::Extensions::Conditioner::ConfigurationError => e
            handle_exception(e, level: :warn, operation: :resolve, task_id: payload[:task_id])
            status = task_status(name: :conditioner_exception)
            { success: false, valid: false, status: status, error: e.message }
          end
        end
      end
    end
  end
end
