# frozen_string_literal: true

require 'legion/extensions/conditioner/helpers/condition'
require 'legion/extensions/conditioner/helpers/stage'

module Legion
  module Extensions
    module Conditioner
      module Runners
        module Conditioner
          include Legion::Extensions::Helpers::Lex
          include Legion::Transport::Task::Protocol::Helper

          def check(conditions:, **payload)
            stage = Legion::Extensions::Conditioner::Helpers::Stage.new
            receipt = stage.admit(packet: payload.merge(conditions: conditions), connected: data_connected?, claim: true)
            return { **receipt } if receipt

            begin
              log.debug '[conditioner] checking condition stage'
              decision = stage.decision(conditions: conditions, values: payload)
              entry = stage.debug_entry(decision: decision, debug: payload[:debug])
              generate_task_log(**entry) if entry
              if decision[:valid]
                dispatch = stage.claimed? ? stage.forward : send_task(**payload)
                return { **dispatch } unless dispatch[:publication]

                log.debug "[conditioner] decision forwarded group=#{decision[:group]} status=#{dispatch[:status]}"
                return { **dispatch, valid: true, explanation: decision }
              end

              outcome = { success: true, valid: false, status: task_status(name: :skipped),
                          task_id: payload[:task_id], explanation: decision }
              log.info "[conditioner] skipped group=#{decision[:group]} visited=#{decision[:visited_clauses]}/#{decision[:clauses]}"
            rescue Legion::Extensions::Conditioner::ConfigurationError => e
              handle_exception(e, level: :warn, operation: :check, task_id: payload[:task_id])
              outcome = { success: false, valid: false, status: task_status(name: :conditioner_failed), task_id: payload[:task_id], error: e.message }
            end

            if stage.claimed?
              stage.settle(outcome: outcome)
            else
              update = task_update(payload[:task_id], outcome[:status], results: outcome) if payload[:task_id]
              raise Legion::Transport::PublishRejected.new(result: update) if update.is_a?(Hash) && update[:accepted] == false

              outcome
            end
          ensure
            stage&.recover
          end

          def send_task(**opts)
            connected = data_connected?
            refusal = Legion::Extensions::Conditioner::Helpers::Stage.new.admit(packet: opts, connected: connected, claim: false)
            return { **refusal } if refusal

            handoff = Legion::Extensions::Conditioner::Helpers::Dispatch.prepare(options: opts, data_connected: connected)
            Legion::Extensions::Conditioner::Helpers::Dispatch.publish(handoff: handoff)
          end
        end
      end
    end
  end
end
