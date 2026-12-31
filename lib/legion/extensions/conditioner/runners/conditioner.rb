# frozen_string_literal: true

require 'legion/extensions/conditioner/helpers/condition'
require 'legion/extensions/conditioner/helpers/dispatch'
require 'legion/transport/task/protocol'
require 'legion/transport'
require 'legion/transport/messages/subtask'

module Legion
  module Extensions
    module Conditioner
      module Runners
        module Conditioner
          include Legion::Extensions::Helpers::Lex
          include Legion::Transport::Task::Protocol::Helper

          def check(conditions:, **payload)
            begin
              log.debug '[conditioner] checking condition stage'
              condition = Legion::Extensions::Conditioner::Condition.new(conditions: conditions, values: payload)
              valid = condition.valid?
              decision = condition.decision_trace
              task_id = payload[:task_id]
              task_id = Integer(task_id, 10, exception: false) if task_id.is_a?(String) && task_id.match?(/\A\d+\z/)
              if payload[:debug] && task_id.is_a?(Integer) && task_id.positive?
                explanation = decision
                generate_task_log(task_id: task_id, function: 'check', runner_class: Legion::Extensions::Conditioner::Runners::Conditioner.to_s,
                                  valid: explanation[:valid],
                                  explanation: { group: explanation[:group], clauses: explanation[:clauses],
                                                 visited_clauses: explanation[:visited_clauses],
                                                 matching_clauses: explanation[:rules].count { |rule| rule[:result] == true } })
              end
              if valid
                dispatch = send_task(**payload)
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

            if payload[:task_id]
              update = task_update(payload[:task_id], outcome[:status], results: outcome)
              raise Legion::Transport::PublishRejected.new(result: update) if update.is_a?(Hash) && update[:accepted] == false
            end

            outcome
          end

          def send_task(**opts)
            fields = Legion::Transport::Task::Protocol::METADATA_FIELDS
            envelope = opts.slice(*fields, :transformation, :results, :args, :kwargs, :function_args, :payload, :runner_id)
            if Legion::Extensions::Conditioner::Helpers::Dispatch.transformation_present?(template: opts[:transformation])
              message = Legion::Transport::Messages::SubTask.new(**envelope, routing_key: task_route(name: :transform))
              status = task_status(name: :transformer_queued)
            else
              connected = envelope[:function_id].is_a?(Integer) && data_connected?
              message = Legion::Extensions::Conditioner::Helpers::Dispatch.destination_task(data_connected: connected, **envelope.except(:transformation))
              status = task_status(name: :queued)
            end
            publication = message.publish!
            log.info "[conditioner] handoff accepted status=#{status} task_id_present=#{!opts[:task_id].nil?}"
            { success: true, task_id: opts[:task_id], status: status, publication: publication }
          rescue Legion::Transport::PublishRejected, IOError, SystemCallError => e
            handle_exception(e, level: :error, handled: false, operation: :send_task)
            raise
          end
        end
      end
    end
  end
end
