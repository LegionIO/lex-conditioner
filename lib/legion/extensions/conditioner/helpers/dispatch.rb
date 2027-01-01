# frozen_string_literal: true

require 'legion/logging/helper'
require 'legion/extensions/conditioner/configuration_error'
require 'legion/transport'
require 'legion/transport/messages/dynamic'
require 'legion/transport/messages/task'
require 'legion/transport/messages/subtask'

module Legion
  module Extensions
    module Conditioner
      module Helpers
        module Dispatch
          extend Legion::Logging::Helper
          extend Legion::Transport::Task::Protocol::Helper

          FIELDS = (Legion::Transport::Task::Protocol::METADATA_FIELDS + %i[transformation results args kwargs function_args payload runner_id]).freeze

          def self.transformation_present?(template:, **)
            case template
            when String then !template.strip.empty?
            when Hash, Array then !template.empty?
            when nil then false
            else raise Legion::Extensions::Conditioner::ConfigurationError, 'transformation must be a String, Hash or Array'
            end
          end

          def self.prepare(options:, data_connected:, bound: false, **)
            envelope = options.slice(*FIELDS)
            types = Legion::Transport::Task::Protocol::MESSAGE_TYPES
            if transformation_present?(template: envelope[:transformation])
              envelope[:routing_key] = task_route(name: :transform)
              envelope[:type] = types.fetch(:transform) if bound
              message = Legion::Transport::Messages::SubTask.new(**envelope)
              status = task_status(name: :transformer_queued)
              type = types.fetch(:transform)
            else
              envelope.delete(:transformation)
              envelope[:args] ||= envelope[:results] || {}
              message = destination_task(data_connected: data_connected, **envelope)
              status = task_status(name: :queued)
              type = types.fetch(:dynamic)
            end
            { message: message, status: status, message_type: type, options: envelope }
          end

          def self.destination_task(data_connected:, **envelope)
            envelope[:args] ||= envelope[:results] || {}
            route = envelope[:runner_routing_key]
            if envelope[:function_id].is_a?(Integer) && data_connected
              log.debug '[conditioner] preparing registered destination'
              envelope[:routing_key] = route if route.is_a?(String) && !route.strip.empty?
              Legion::Transport::Messages::Dynamic.new(**envelope)
            else
              function = envelope[:function]
              unless route.is_a?(String) && !route.strip.empty? && function.is_a?(String) && !function.strip.empty?
                raise Legion::Extensions::Conditioner::ConfigurationError, 'Condition passed but no downstream routing key and function are configured'
              end

              log.debug '[conditioner] preparing explicit destination'
              exchange = route.include?('.runners.') ? route.rpartition('.runners.').first : route.split('.').first
              Legion::Transport::Messages::Task.new(**envelope, routing_key: route, exchange: exchange)
            end
          end

          def self.canonical(handoff:, target:, **)
            message = handoff[:message]
            options = handoff[:options]
            if message.is_a?(Legion::Transport::Messages::Dynamic)
              # Pin the very records Dynamic uses for its body and exchange before
              # the last bound comparison, including any cached registrations.
              function = message.function
              runner = function&.runner
              extension = runner&.extension
              rows = { function: function, runner: runner, extension: extension }
              return unless target.all? { |key, expected| rows[key] && rows[key].values.slice(*expected.keys).eql?(expected) }
            end
            exchange = message.exchange.declaration(name: message.publish_exchange_name, tenant_id: options[:tenant_id])
            { message_type: handoff[:message_type], options: options.merge(exchange: exchange[:name], routing_key: message.routing_key) }
          end

          def self.publish(handoff:, **policy)
            publication = handoff[:message].publish!(**policy)
            status = handoff[:status]
            task_id = handoff[:options][:task_id]
            log.info "[conditioner] handoff accepted status=#{status} task_id_present=#{!task_id.nil?}"
            { success: true, task_id: task_id, status: status, publication: publication }
          rescue Legion::Transport::PublishRejected, IOError, SystemCallError => e
            handle_exception(e, level: :error, handled: false, operation: :send_task)
            raise
          end
        end
      end
    end
  end
end
