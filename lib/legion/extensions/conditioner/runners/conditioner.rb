# frozen_string_literal: true

require 'legion/extensions/conditioner/helpers/condition'
require 'legion/transport/task/protocol'
require 'legion/transport'
require 'legion/transport/messages/dynamic'
require 'legion/transport/messages/subtask'
require 'legion/transport/messages/task'

module Legion
  module Extensions
    module Conditioner
      module Runners
        module Conditioner
          include Legion::Extensions::Helpers::Lex
          include Legion::Transport::Task::Protocol::Helper

          def check(conditions:, **payload)
            begin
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
                log.debug "Condition forwarded task_id=#{payload[:task_id]} status=#{dispatch[:status]}"
                return { **dispatch, valid: true, explanation: decision }
              end

              outcome = { success: true, valid: false, status: task_status(name: :skipped),
                          task_id: payload[:task_id], explanation: decision }
              log.debug "Condition rejected task_id=#{payload[:task_id]}"
            rescue Legion::Extensions::Conditioner::ConfigurationError => e
              handle_exception(e, level: :error, operation: :check, task_id: payload[:task_id])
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
            if transformation_present?(template: opts[:transformation])
              message = Legion::Transport::Messages::SubTask.new(**envelope, routing_key: task_route(name: :transform))
              status = task_status(name: :transformer_queued)
            else
              message = destination_task(**envelope.except(:transformation))
              status = task_status(name: :queued)
            end
            { success: true, task_id: opts[:task_id], status: status, publication: message.publish! }
          end

          private

          def transformation_present?(template:, **)
            case template
            when String then !template.strip.empty?
            when Hash, Array then !template.empty?
            when nil then false
            else raise Legion::Extensions::Conditioner::ConfigurationError, 'transformation must be a String, Hash or Array'
            end
          end

          def destination_task(**envelope)
            envelope[:args] ||= envelope[:results] || {}
            route = envelope[:runner_routing_key]
            if envelope[:function_id].is_a?(Integer) && data_connected?
              envelope[:routing_key] = route if route.is_a?(String) && !route.strip.empty?
              Legion::Transport::Messages::Dynamic.new(**envelope)
            else
              function = envelope[:function]
              unless route.is_a?(String) && !route.strip.empty? && function.is_a?(String) && !function.strip.empty?
                raise Legion::Extensions::Conditioner::ConfigurationError, 'Condition passed but no downstream routing key and function are configured'
              end

              exchange = route.include?('.runners.') ? route.rpartition('.runners.').first : route.split('.').first
              Legion::Transport::Messages::Task.new(**envelope, routing_key: route, exchange: exchange)
            end
          end
        end
      end
    end
  end
end
