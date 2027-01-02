# frozen_string_literal: true

require 'legion/data'
require 'legion/transport'

module Legion
  module Extensions
    module Conditioner
      module Helpers
        module StageGraph
          extend Legion::Logging::Helper
          extend Legion::JSON::Helper

          # Keep original column values (including serialized definitions). Data checks
          # the complete membership and all of these fields in each bound UPDATE.
          def self.snapshot(binding:, **)
            chain_id = binding[:chain_id]
            chain = Legion::Data::Model::Chain.where(name: binding[:chain_name], active: true).limit(2).all
            return unless chain.size == 1 && chain.first.id == chain_id

            fields = Legion::Data::Model::Task::BOUND_GRAPH_FIELDS
            edges = Legion::Data::Model::Relationship.where(chain_id: chain_id).order(:id).all.map { |row| row.values.slice(*fields[:relationships]) }
            ids = edges.flat_map { |edge| edge.values_at(:trigger_id, :action_id) }.uniq
            return if ids.include?(nil)

            graph = { chain: chain.first.values.slice(*fields[:chain]), relationships: edges }
            graph.merge!(endpoints(ids: ids))
            revision = Legion::Data::Model::Task.idempotency_key_for({ tenant_id: binding[:tenant_id], graph: graph })
            return unless revision == binding[:graph_revision]

            # The operational digest covers edge endpoints. The Data predicate
            # additionally includes the root even when it has no incident edge.
            root = binding[:root_function_id]
            unless ids.include?(root)
              endpoints(ids: [root]).each do |collection, rows|
                graph[collection] = (graph[collection] + rows).uniq { |row| row[:id] }.sort_by { |row| row[:id] }
              end
            end
            graph.merge(root_function_id: root)
          end

          def self.endpoints(ids:, **)
            fields = Legion::Data::Model::Task::BOUND_GRAPH_FIELDS
            functions = Legion::Data::Model::Function.where(id: ids).order(:id).all.map { |row| row.values.slice(*fields[:functions]) }
            runners = Legion::Data::Model::Runner.where(id: functions.map { |row| row[:runner_id] }.uniq).order(:id).all
            extensions = Legion::Data::Model::Extension.where(id: runners.map { |row| row[:extension_id] }.uniq).order(:id).all
            { functions: functions, runners: runners.map { |row| row.values.slice(*fields[:runners]) },
              extensions: extensions.map { |row| row.values.slice(*fields[:extensions]) } }
          end

          def self.registration(graph:, id:, tenant_id:, **)
            function = graph[:functions].find { |row| row[:id] == id }
            runner = graph[:runners].find { |row| row[:id] == function&.[](:runner_id) }
            extension = graph[:extensions].find { |row| row[:id] == runner&.[](:extension_id) }
            return unless [function, runner, extension].all? { |row| row && row[:active] && (row[:tenant_id].nil? || row[:tenant_id] == tenant_id) }
            return unless [function[:name], runner[:namespace]].all? { |value| value.is_a?(String) && !value.strip.empty? }

            { function: function, runner: runner, extension: extension }
          end

          def self.target(graph:, task:, parent:, dispatch:, **)
            return unless graph

            edge = graph[:relationships].find { |row| row[:id] == task[:relationship_id] }
            return unless edge_matches?(edge: edge, task: task, parent: parent, dispatch: dispatch)

            tenant = task[:tenant_id]
            return unless registration(graph: graph, id: graph[:root_function_id], tenant_id: tenant)

            trigger = registration(graph: graph, id: edge[:trigger_id], tenant_id: tenant)
            target = registration(graph: graph, id: edge[:action_id], tenant_id: tenant)
            # The registered root and trigger have already run. Only the action needs a fleet route.
            return unless trigger && target && target[:function][:remote_invocable]

            exchange = target[:extension][:exchange]
            return unless exchange.is_a?(String) && !exchange.strip.empty?
            return unless dispatch[:target_revision] == Legion::Data::Model::Task.idempotency_key_for(target)

            runner = target[:runner]
            prefix = runner[:routing_key]
            prefix = "#{exchange}.#{runner[:queue]}" if prefix.to_s.strip.empty?
            name = target[:function][:name]
            expected = { function: name, runner_class: runner[:namespace], runner_id: runner[:id], runner_routing_key: "#{prefix}.#{name}",
                         trigger_function_id: edge[:trigger_id], trigger_runner_id: trigger[:runner][:id] }
            target if dispatch[:options].slice(*expected.keys).eql?(expected)
          end

          def self.edge_matches?(edge:, task:, parent:, dispatch:, **)
            return false unless edge && edge[:active] && edge[:relationship_type] == 'chain' && edge.eql?(dispatch[:relationship_snapshot])
            return false unless edge[:trigger_id] == parent[:function_id] && edge[:action_id] == task[:function_id]
            return false unless edge[:delay].is_a?(Numeric) && edge[:delay] >= 0 && task[:task_delay] == edge[:delay].ceil

            rules_match?(edge: edge, options: dispatch[:options])
          end

          def self.rules_match?(edge:, options:, **)
            rules = edge[:options].to_s.strip.empty? ? {} : json_load(edge[:options])
            return false unless rules.is_a?(Hash) && !edge[:conditions].to_s.strip.empty?

            expected = edge.slice(:conditions, :transformation, :debug, :engine).compact.merge(rules.slice(:schema, :engine_options))
            options.slice(:conditions, :transformation, :debug, :engine, :schema, :engine_options).eql?(expected)
          end
        end
      end
    end
  end
end
