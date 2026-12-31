# frozen_string_literal: true

require 'legion/logging/helper'
require 'legion/extensions/conditioner/configuration_error'
require 'legion/transport/messages/dynamic'
require 'legion/transport/messages/task'

module Legion
  module Extensions
    module Conditioner
      module Helpers
        module Dispatch
          extend Legion::Logging::Helper

          def self.transformation_present?(template:, **)
            case template
            when String then !template.strip.empty?
            when Hash, Array then !template.empty?
            when nil then false
            else raise Legion::Extensions::Conditioner::ConfigurationError, 'transformation must be a String, Hash or Array'
            end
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
        end
      end
    end
  end
end
