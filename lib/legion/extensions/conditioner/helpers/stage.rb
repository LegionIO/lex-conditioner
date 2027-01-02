# frozen_string_literal: true

require 'time'
require 'legion/json/helper'
require 'legion/extensions/conditioner/helpers/condition'
require 'legion/extensions/conditioner/helpers/dispatch'
require 'legion/extensions/conditioner/helpers/stage_graph'

module Legion
  module Extensions
    module Conditioner
      module Helpers
        # One instance per delivery. Never reconstruct write authority from a
        # reloaded row, a delivery header or a caller-supplied keyword.
        class Stage
          include Legion::Logging::Helper
          include Legion::JSON::Helper
          include Legion::Data::Helper
          include Legion::Transport::Task::Protocol::Helper

          BINDING = %i[entry_binding relationship_snapshot target_revision].freeze
          EVIDENCE = (BINDING + %i[bound_submission_key conditioner_publication]).freeze
          LINEAGE = %i[parent_id master_id function_id relationship_id depth tenant_id].freeze
          INPUT = (Legion::Extensions::Conditioner::Helpers::Dispatch::FIELDS + [:conditions]).freeze

          def admit(packet:, connected:, claim:, **)
            @id = packet[:task_id]
            @id = Integer(@id, 10) if @id.is_a?(String) && @id.match?(/\A\d+\z/)
            candidate = candidate?(packet: packet)
            unless connected && @id.is_a?(Integer) && @id.positive?
              return unless candidate

              return blocked(reason: connected ? :stage_identity_mismatch : :stage_storage_unavailable)
            end

            return blocked(reason: :stage_storage_unavailable) unless storage_ready?

            @original = task_snapshot(id: @id)
            @dispatch = stored(task: @original)
            return unless managed?(packet: packet, candidate: candidate)
            return blocked unless claim

            claim_delivery(packet: packet)
          rescue Legion::JSON::ParseError => e
            handle_exception(e, level: :warn, operation: :read_condition_stage, task_id: @id)
            blocked
          end

          def claim_delivery(packet:, **)
            return blocked unless @original && @dispatch.is_a?(Hash) && @dispatch[:options].is_a?(Hash)
            return blocked unless native_input?(packet: packet) && bound_identity?

            return duplicate(task: @original) if advanced?(task: @original)
            return blocked unless @original[:status] == task_status(name: :conditioner_queued) && original_input?

            @graph = Legion::Extensions::Conditioner::Helpers::StageGraph.snapshot(binding: @dispatch[:entry_binding])
            @target = Legion::Extensions::Conditioner::Helpers::StageGraph.target(graph: @graph, task: @original, parent: @parent, dispatch: @dispatch)
            return blocked(reason: :stage_route_unavailable) unless @target
            return blocked unless eligible?

            transition(expected: @original, values: { status: task_status(name: :dispatching) })
          end

          def candidate?(packet:, **)
            return true if packet.keys.intersect?(EVIDENCE)

            lineage = packet.keys.intersect?(%i[parent_id master_id relationship_id chain_id trigger_function_id trigger_runner_id])
            native = packet.key?(:task_protocol_version) || packet.key?(:trigger_function_id) || packet.key?(:trigger_runner_id)
            native ||= packet.key?(:function_id) && packet.key?(:runner_id) && packet.key?(:function_args)
            (native && lineage) || (packet.key?(:task_protocol_version) && packet.key?(:function_id) && packet.key?(:task_id))
          end

          def storage_ready?(**)
            return false unless data_connected?
            return false if Legion::Data::Connection.fallback_active?
            return false unless (%w[task chain relationship function runner extension] - Array(Legion::Data::Models.loaded_models)).empty?

            [Legion::Data::Model::Task, Legion::Data::Model::Chain, Legion::Data::Model::Relationship,
             Legion::Data::Model::Function, Legion::Data::Model::Runner, Legion::Data::Model::Extension].all? do |model|
              Legion::Data::Models.validate_shared_binding!(model: model)
            end
          rescue ::Sequel::Error => e
            handle_exception(e, level: :warn, operation: :validate_condition_storage, task_id: @id)
            false
          end

          def task_snapshot(id:, **)
            return unless id.is_a?(Integer) && id.positive?

            row = Legion::Data::Model::Task.where(id: id).first
            row&.values&.slice(*Legion::Data::Model::Task::BOUND_TASK_FIELDS, :bound_submission_key, :idempotency_key, :task_delay,
                               :execution_token, :attempt_id, :deadline_at)
          end

          def stored(task:, **)
            return unless task && task[:payload]

            json_load(task[:payload])
          end

          def managed?(packet:, candidate:, **)
            return true if packet.keys.intersect?(EVIDENCE) || @original&.[](:bound_submission_key)

            if @dispatch.is_a?(Hash)
              return true if @dispatch.keys.intersect?(EVIDENCE)

              options = @dispatch[:options]
              return true if @dispatch[:message_type] == 'subtask' && options.is_a?(Hash) && options.keys.intersect?(%i[exchange type])
            end

            candidate && !unbound_child?(packet: packet)
          end

          # A canonical unbound child has no bound publication identity. Only
          # accept it as legacy when the stored child and its lineage agree.
          def unbound_child?(packet:, **)
            return false unless @original && @dispatch.is_a?(Hash) && @dispatch[:message_type] == 'subtask'

            options = @dispatch[:options]
            return false unless options.is_a?(Hash) && packet[:task_id].eql?(@id)
            return false if options.keys.intersect?(%i[type exchange task_id])
            return false unless LINEAGE.all? { |key| options[key] == @original[key] && packet[key] == @original[key] }
            return false if packet.key?(:conditions) && options[:conditions] != packet[:conditions]

            @original.values_at(:parent_id, :master_id).compact.uniq.all? { |id| unbound_parent?(id: id) }
          end

          def unbound_parent?(id:, **)
            row = task_snapshot(id: id)
            payload = stored(task: row)
            row && !row[:bound_submission_key] && !(payload.is_a?(Hash) && payload.keys.intersect?(EVIDENCE))
          end

          def native_input?(packet:, **)
            return false unless packet[:task_protocol_version].eql?(Legion::Transport::Task::Protocol::VERSION)
            return false if packet.keys.intersect?(EVIDENCE + %i[execution execution_token attempt_id])
            return false unless packet[:task_id] == @id && LINEAGE.all? { |key| packet[key].eql?(@original[key]) }

            # A retry still describes the incoming SubTask after the saved dispatch has advanced.
            return false if packet.key?(:type) && packet[:type] != Legion::Transport::Task::Protocol::MESSAGE_TYPES.fetch(:subtask)
            if packet.key?(:exchange) && packet[:exchange] != Legion::Transport::Exchanges::Task.declaration(tenant_id: @original[:tenant_id])[:name]
              return false
            end

            retry_queue = Legion::Transport::TenantTopology.queue_name('task.conditioner', tenant_id: @original[:tenant_id])
            return false unless [task_route(name: :conditioner), 'task.subtask', retry_queue].include?(packet[:routing_key])

            @input = json_load(json_dump(packet.slice(*INPUT)))
            evidence = @dispatch[:conditioner_publication]
            return evidence.is_a?(Hash) && evidence[:input_digest] == Legion::Data::Model::Task.idempotency_key_for(@input) if evidence

            expected = @dispatch[:options].slice(*INPUT)
            # The producer omits blank templates when constructing SubTask.
            expected.delete(:transformation) if !@input.key?(:transformation) && expected[:transformation].to_s.strip.empty?
            @input.eql?(expected)
          end

          def bound_identity?(**)
            binding = @dispatch[:entry_binding]
            return false unless @dispatch[:relationship_type] == 'chain' && @dispatch[:relationship_snapshot].is_a?(Hash)
            return false unless @dispatch[:target_revision].is_a?(String) && valid_binding?(binding: binding)

            @parent = task_snapshot(id: @original[:parent_id])
            @root = task_snapshot(id: @original[:master_id])
            return false unless @parent && @root && @root[:parent_id].nil? && @root[:function_id] == binding[:root_function_id]

            lineage_matches?(binding: binding)
          end

          def valid_binding?(binding:, **)
            return false unless binding.is_a?(Hash) && binding.key?(:tenant_id)
            return false unless %i[chain_name scope_kind scope_ref].all? { |key| binding[key].is_a?(String) && !binding[key].strip.empty? }
            return false unless %i[chain_id root_function_id].all? { |key| binding[key].is_a?(Integer) && binding[key].positive? }
            return false unless binding[:tenant_id] == @original[:tenant_id] && binding[:chain_id] == @input[:chain_id]

            binding[:graph_revision].is_a?(String) && binding[:graph_revision].match?(/\A[0-9a-f]{64}\z/)
          end

          def lineage_matches?(binding:, **)
            return false unless @original[:master_id] == (@parent[:master_id] || @parent[:id]) && @original[:depth] == @parent[:depth] + 1

            [@parent, @root].all? do |row|
              payload = stored(task: row)
              row[:tenant_id] == binding[:tenant_id] && payload.is_a?(Hash) && payload[:entry_binding].eql?(binding)
            end
          end

          def original_input?(**)
            options = @dispatch[:options]
            type = Legion::Transport::Task::Protocol::MESSAGE_TYPES.fetch(:subtask)
            return false unless @dispatch[:message_type] == type && options[:type] == type && options[:routing_key] == task_route(name: :conditioner)
            return false unless options[:exchange] == Legion::Transport::Exchanges::Task.declaration(tenant_id: @original[:tenant_id])[:name]
            return false unless options[:message_id] == @id && !options[:correlation_id].to_s.strip.empty?
            return false if @dispatch.keys.intersect?(%i[execution conditioner_publication])
            return false unless %i[task_id parent_id master_id chain_id relationship_id function_id depth].all? { |key| options[key].is_a?(Integer) }
            return false unless @original.values_at(:execution_token, :attempt_id, :results).all?(&:nil?)
            return false unless (options.keys - INPUT - %i[type routing_key exchange]).empty?

            child_result?(options: options)
          end

          def child_result?(options:, **)
            return false unless @original[:function_args] && @parent[:function_args] && @parent[:results]

            index = @dispatch[:child_index]
            return false unless index.is_a?(Integer) && index >= 0

            key = Legion::Data::Model::Task.idempotency_key_for("task:#{@parent[:id]}:relationship:#{@original[:relationship_id]}:child:#{index}")
            return false unless @original[:idempotency_key] == key && @original[:bound_submission_key] == key

            results = json_load(@parent[:results])
            return false if results.is_a?(Array) ? index >= results.size : !index.zero?

            result = results.is_a?(Array) ? results[index] : results
            return false unless options.key?(:results) && result.eql?(options[:results])

            arguments_match?(options: options, result: result)
          end

          def arguments_match?(options:, result:, **)
            args = json_load(@parent[:function_args])
            args.is_a?(Hash) && args.eql?(options[:function_args]) && options[:args].eql?(result.is_a?(Hash) ? result : args) &&
              options[:args].eql?(json_load(@original[:function_args]))
          end

          # A completed local root stores its arguments on the Task and only its binding in the payload.
          def local_root?(row:, saved:, **)
            return false unless row[:id] == @root[:id] && saved.keys == [:entry_binding] && row[:function_args] && row[:results]
            return false if row[:master_id] || row[:relationship_id] || row[:bound_submission_key]

            @graph[:functions].any? { |function| function[:id] == row[:function_id] && function[:remote_invocable] == false }
          end

          def eligible?(**)
            now = Time.now
            return false unless [@parent, @root].all? { |row| row[:status] == task_status(name: :completed) }

            [@original, @parent, @root].all? do |row|
              saved = stored(task: row)
              next false if row[:cancelled_at]
              next false unless saved[:options].is_a?(Hash) || local_root?(row: row, saved: saved)

              [row[:deadline_at], saved.dig(:options, :deadline_at)].compact.all? do |deadline|
                deadline = Time.parse(deadline) if deadline.is_a?(String)
                deadline.is_a?(Time) && deadline > now
              end
            end
          rescue ArgumentError => e
            handle_exception(e, level: :warn, operation: :condition_deadline, task_id: @id)
            false
          end

          def claimed?(**)
            !@expected.nil?
          end

          def transition(expected:, values:, **)
            return blocked(reason: :stage_storage_unavailable) unless storage_ready?

            change = Legion::Data::Model::Task.update_bound(expected_task: expected, values: values, expected_graph: @graph, expected_parent: @parent)
            unless change[:success] && change[:changed]
              return blocked(reason: :stage_storage_unavailable) if change[:reason] == :unavailable

              return conflict(expected: expected)
            end

            @expected = expected.merge(values)
            nil
          end

          def decision(conditions:, values:, **)
            # Only committed fields can become facts for a bound decision.
            if claimed?
              conditions = @input.fetch(:conditions)
              values = @input.except(:conditions)
            end
            condition = Legion::Extensions::Conditioner::Condition.new(conditions: conditions, values: values)
            condition.validate_configuration!(require_objects: claimed?)
            condition.decision_trace
          rescue Legion::JSON::ParseError, RegexpError => e
            raise unless claimed?

            raise Legion::Extensions::Conditioner::ConfigurationError, e.message
          end

          def debug_entry(decision:, debug:, **)
            return unless debug && @id.is_a?(Integer) && @id.positive?

            summary = decision.slice(:group, :clauses, :visited_clauses)
            summary[:matching_clauses] = decision[:rules].count { |rule| rule[:result] == true }
            { task_id: @id, function: 'check', runner_class: Legion::Extensions::Conditioner::Runners::Conditioner.to_s,
              valid: decision[:valid], explanation: summary }
          end

          def settle(outcome:, **)
            return blocked(reason: :stage_storage_unavailable) unless storage_ready?

            change = Legion::Data::Model::Task.update_matching(expected_task: @expected,
                                                               values:        { status: outcome[:status], results: json_dump(outcome) })
            return blocked(reason: :stage_storage_unavailable) if change[:reason] == :unavailable
            return conflict(expected: @expected) unless change[:success] && change[:changed]

            @expected = nil
            Legion::Transport::Messages::TaskUpdate.new(task_id: @id, tenant_id: @original[:tenant_id], status: outcome[:status], results: outcome).publish!
            outcome
          end

          def forward(**)
            return blocked(reason: :stage_storage_unavailable) unless storage_ready?

            handoff = Legion::Extensions::Conditioner::Helpers::Dispatch.prepare(options: @input, data_connected: true, bound: true)
            canonical = Legion::Extensions::Conditioner::Helpers::Dispatch.canonical(handoff: handoff, target: @target)
            return blocked(reason: :stage_route_unavailable) unless canonical
            return blocked unless task_snapshot(id: @root[:id]).eql?(@root) && eligible?

            @evidence = canonical[:options].slice(:exchange, :routing_key, :message_id, :correlation_id)
            @evidence.merge!(status: 'prepared', accepted: nil, input_digest: Legion::Data::Model::Task.idempotency_key_for(@input))
            @prepared = @dispatch.merge(canonical, conditioner_publication: @evidence)
            lost = transition(expected: @expected, values: { status: handoff[:status], payload: json_dump(@prepared) })
            return lost if lost

            publish(handoff: handoff)
          end

          def publish(handoff:, **)
            @uncertain = :interrupted
            receipt = Legion::Extensions::Conditioner::Helpers::Dispatch.publish(handoff: handoff, publisher_confirm: true, mandatory: true,
                                                                                 return_result: true, spool: false)
            @expected = nil
            receipt
          rescue Legion::Transport::PublishRejected => e
            result = e.result
            definite = result[:accepted] == false && %i[unroutable nacked].include?(result[:status])
            @uncertain = definite ? nil : (result[:status] || :unknown)
            raise
          rescue Legion::Transport::EncryptionNotReady, Legion::Transport::PayloadTooLarge, Legion::Transport::TenantQuota::QuotaExceededError,
                 Legion::Transport::Settings::ConfigurationError => e
            @uncertain = nil
            handle_exception(e, level: :error, handled: false, operation: :prepare_publication, task_id: @id)
            raise
          end

          # Also runs for non-StandardError unwinds. Never replay an ambiguous
          # attempt or write over a consumer that has already taken the task.
          def recover(**)
            return unless claimed?
            return blocked(reason: :stage_storage_unavailable) unless storage_ready?

            values = if @uncertain
                       evidence = @evidence.merge(status: @uncertain)
                       { status: task_status(name: :unknown), payload: json_dump(@prepared.merge(conditioner_publication: evidence)) }
                     else
                       @original.slice(:status, :payload)
                     end
            result = Legion::Data::Model::Task.update_matching(expected_task: @expected, values: values)
            return if result[:success] && result[:changed]

            log.warn "[conditioner] recovery comparison lost task_id=#{@id} reason=#{result[:reason]}"
          end

          def conflict(expected:, **)
            current = task_snapshot(id: @id)
            return blocked unless current
            return blocked(reason: :stage_route_unavailable) if expected.eql?(current)

            @expected = nil
            return blocked unless advanced?(task: current) && !current[:cancelled_at]
            return blocked unless current.slice(*LINEAGE, :bound_submission_key).eql?(@original.slice(*LINEAGE, :bound_submission_key))

            payload = stored(task: current)
            return blocked unless payload.is_a?(Hash) && payload.slice(*BINDING).eql?(@dispatch.slice(*BINDING))
            return blocked unless payload[:options].eql?(@dispatch[:options]) ||
                                  payload.dig(:conditioner_publication, :input_digest) == Legion::Data::Model::Task.idempotency_key_for(@input)

            duplicate(task: current)
          end

          def advanced?(task:, **)
            statuses = Legion::Transport::Task::Protocol::STATUSES
            task_terminal_status?(status: task[:status]) || statuses.values_at(:dispatching, :queued, :transformer_queued, :transformer_succeeded,
                                                                               :running, :retry_pending).include?(task[:status])
          end

          def duplicate(task:, **)
            if [task_status(name: :dispatching), task_status(name: :unknown), task_status(name: :queued),
                task_status(name: :transformer_queued)].include?(task[:status])
              log.warn "[conditioner] duplicate task_id=#{@id} status=#{task[:status]} delivery unverified, reconcile before replay"
            else
              log.info "[conditioner] duplicate task_id=#{@id} status=#{task[:status]}"
            end
            { success: true, valid: false, duplicate: true, task_id: @id, status: task[:status] }
          end

          def blocked(reason: :stage_identity_mismatch, **)
            log.warn "[conditioner] blocked task_id=#{@id if @id.is_a?(Integer)} reason=#{reason}"
            { success: false, valid: false, status: task_status(name: :blocked), task_id: @id, reason: reason }
          end
        end
      end
    end
  end
end
