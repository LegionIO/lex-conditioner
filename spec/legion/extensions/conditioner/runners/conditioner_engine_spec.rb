# frozen_string_literal: true

require 'spec_helper'
require 'conditioner_stage'
require 'legion/extensions/conditioner/runners/conditioner'

RSpec.describe Legion::Extensions::Conditioner::Runners::Conditioner do
  let(:runner) { Class.new { include Legion::Extensions::Conditioner::Runners::Conditioner }.new }

  it 'retains policy context, lineage, engine options and business arguments in the downstream message' do
    received = nil
    allow(Legion::Transport::Messages::SubTask).to receive(:new).and_wrap_original do |original, **options|
      original.call(**options).tap do |message|
        allow(message).to receive(:publish!) do
          received = message.message
          { accepted: true, status: :confirmed }
        end
      end
    end
    envelope = {
      task_id: 12, parent_id: 11, master_id: 10, chain_id: 4, relationship_id: 5,
      function: 'run', runner_class: 'Example', runner_routing_key: 'example.run',
      principal_id: 'alice', principal_type: 'user', worker_id: 'worker-1', tenant_id: 'tenant-1',
      originating_principal_id: 'originator', originating_principal_type: 'user',
      correlation_id: 'correlation-1', message_id: 'message-1', source: 'scheduler', depth: 2,
      schedule_id: 8, occurrence_id: 'occurrence-1', definition_version: 3,
      engine: 'erb', engine_options: { trim_mode: '-' }, schema: { type: 'object' },
      transformation: '{}', results: { items: [1, 2] }, args: { customer: 'abc' },
      kwargs: { region: 'west' }, function_args: { limit: 2 }, payload: { request: 'request-1' }
    }

    result = runner.send_task(**envelope)
    expect(result).to include(success: true, status: 'transformer.queued')
    expect(received).to include(envelope)
    expect(received).not_to have_key(:conditions)
  end

  describe 'bound native deliveries' do
    include ConditionerStageExamples

    let(:sends) { [] }
    let(:options) { stage_fixture }
    let(:packet) { delivery(options: options) }
    let(:accepted) { { accepted: true, status: :accepted } }
    let(:transport_result) { -> { accepted } }

    around do |example|
      with_stage_database do
        Legion::Settings.with_overlay(transport: { messages: { encrypt: false } }) { example.run }
      end
    end

    before do
      # Intercept only the broker boundary. Message#publish! still serializes
      # the actual body, constructs the headers and interprets the confirmation.
      allow(Legion::Transport::Exchange).to receive(:cached_instance) { |name:, **| double(name: name) }
      allow(Legion::Transport::Publisher).to receive(:publish) do |payload:, envelope:, exchange:, publisher_confirm:, mandatory:, **|
        sends << { body: Legion::JSON.load(payload), headers: Legion::JSON.load(Legion::JSON.dump(envelope[:headers])),
                   type: envelope[:type], route: envelope[:routing_key], exchange: exchange.name, confirmed: publisher_confirm, mandatory: mandatory,
                   task: child.values, dispatch: saved }
        transport_result.call
      end
    end

    [nil, '$.results.dispatch'].each do |mapping|
      context "with mapping #{mapping.inspect}" do
        let(:options) { stage_fixture(mapping: mapping) }

        it 'admits only one competing packet and persists the exact native handoff before publication' do
          first = packet
          second = delivery(options: options)
          original = saved
          expect(Legion::Extensions::Conditioner::Condition).to receive(:new).once.and_call_original
          ready = Queue.new
          start = Queue.new
          allow(Legion::Data::Model::Task).to receive(:update_bound).and_wrap_original do |write, **args|
            if args[:expected_task][:status] == 'conditioner.queued'
              ready << true
              raise 'claim rendezvous timed out' unless start.pop(timeout: 10)
            end
            write.call(**args)
          end
          workers = [first, second].map { |input| Thread.new { runner.check(**input) } }
          2.times { expect(ready.pop(timeout: 10)).to be(true) }
          2.times { start << true }
          results = workers.map(&:value)
          status = mapping ? 'transformer.queued' : 'task.queued'
          route = mapping ? 'task.subtask.transform' : options[:runner_routing_key]
          expect(results).to contain_exactly(include(success: true, valid: true, status: status, task_id: 12, publication: accepted),
                                             include(success: true, valid: false, duplicate: true, task_id: 12))
          expect(runner.check(**first)).to include(duplicate: true, status: status)
          expect(sends.size).to eq(1)
          sent = sends.first
          expect(sent).to include(confirmed: true, mandatory: true, exchange: mapping ? 'task' : 'lex.example', route: route,
                                  type: mapping ? 'transform' : 'task')
          expect(sent[:task]).to include(status: status, id: 12, function_args: Legion::JSON.dump(options[:args]))
          expect(sent[:dispatch]).to include(original.except(:options, :message_type))
          expect(sent[:dispatch][:message_type]).to eq(mapping ? 'transform' : 'dynamic')
          expect(sent[:dispatch][:options].except(:type)).to eq(options.except(:conditions, :type).merge(routing_key: route, exchange: sent[:exchange]))
          expect(sent[:body]).to eq(sent[:dispatch][:options].except(:type, :exchange, :routing_key))
          expect(sent[:headers]).to include(options.slice(*Legion::Transport::Task::Protocol::METADATA_FIELDS))
          expect(sent[:headers]).not_to have_key(:entry_binding)
          expect(child[:status]).to eq(status)
        end
      end
    end

    [[0, nil], [5, '$.results.dispatch']].each do |delay, mapping|
      it "forwards once from a completed local root after a #{delay}s relationship delay" do
        input = delivery(options: stage_fixture(local_source: true, delay: delay, mapping: mapping))
        original = saved
        parent = Legion::Data::Model::Task[11].values
        status = mapping ? 'transformer.queued' : 'task.queued'
        route = mapping ? 'task.subtask.transform' : input[:runner_routing_key]
        expect(runner.check(**input)).to include(success: true, valid: true, status: status, task_id: 12)
        expect(runner.check(**input)).to include(duplicate: true, status: status)
        expect(sends).to contain_exactly(include(route: route, exchange: mapping ? 'task' : 'lex.example',
                                                 body: include(task_id: 12, master_id: 11, parent_id: 11, args: input[:results])))
        expect(saved).to include(original.slice(:entry_binding, :relationship_snapshot, :target_revision))
        expect(Legion::Data::Model::Task[11].values).to eq(parent)
      end
    end

    [{ destination: { remote_invocable: false } }, { destination: { exchange: nil }, delay: 5, mapping: '$.results.dispatch' },
     { source_attributes: { active: false } }, { source_attributes: { tenant_id: 'other' } }].each do |registration|
      it "rejects an ineligible endpoint with a matching graph revision (#{registration})" do
        input = delivery(options: stage_fixture(local_source: true, **registration))
        original = child.values
        expect(Legion::Extensions::Conditioner::Helpers::StageGraph.snapshot(binding: saved[:entry_binding])).not_to be_nil
        expect(runner.check(**input)).to include(status: 'task.blocked', reason: :stage_route_unavailable)
        expect(child.values).to eq(original)
        expect(sends).to be_empty
      end
    end

    it 'accepts a locally run fleet-capable root on a later hop only without dispatch markers' do
      input = packet
      root = Legion::Data::Model::Task[10]
      root.update(payload: Legion::JSON.dump(saved.slice(:entry_binding)))
      %i[bound_submission_key idempotency_key].each do |field|
        root.update(field => 'b' * 64)
        expect(runner.check(**input)).to include(reason: :stage_identity_mismatch)
        root.update(field => nil)
      end
      expect(sends).to be_empty
      expect(runner.check(**input)).to include(valid: true, status: 'task.queued')
      expect(sends).to contain_exactly(include(route: input[:runner_routing_key]))
    end

    it 'preserves local root cancellation and rejects incomplete dispatch evidence before evaluating a non-match' do
      input = delivery(options: stage_fixture(local_source: true, results: { outcome: 'rejected' }))
      root = Legion::Data::Model::Task[11]
      original = root[:payload]
      root.update(cancelled_at: Time.now)
      expect(runner.check(**input)).to include(status: 'task.blocked')
      root.update(cancelled_at: nil, payload: Legion::JSON.dump({ entry_binding: saved[:entry_binding], message_type: 'dynamic' }))
      expect(runner.check(**input)).to include(status: 'task.blocked')
      expect(sends).to be_empty
      root.update(payload: original)
      expect(runner.check(**input)).to include(status: 'task.skipped', valid: false)
      expect(sends).to contain_exactly(include(route: 'task.update'))
    end

    it 'stores a skipped outcome before reporting it without publishing a destination' do
      input = delivery(options: stage_fixture(results: { outcome: 'rejected' }))
      outcome = runner.check(**input)
      expect(outcome).to include(valid: false, success: true, status: 'task.skipped', task_id: 12)
      expect(sends).to contain_exactly(include(route: 'task.update', task: include(status: 'task.skipped')))
      expect(Legion::JSON.load(child[:results])).to eq(sends.first[:body][:results])
      expect(runner.check(**input)).to include(duplicate: true, status: 'task.skipped')
    end

    it 'settles a configuration failure once and retains the result if reporting fails' do
      input = delivery(options: stage_fixture(conditions: '{"all":[{"fact":"value","operator":"unknown"}]}'))
      allow(transport_result).to receive(:call).and_return({ accepted: false, status: :nacked })
      expect { runner.check(**input) }.to raise_error(Legion::Transport::PublishRejected)
      expect(Legion::JSON.load(child[:results])).to include(success: false, status: 'conditioner.failed', error: /operator/)
      expect(runner.check(**input)).to include(duplicate: true, status: 'conditioner.failed')
      expect(sends).to contain_exactly(include(route: 'task.update'))
    end

    it 'propagates a programming error and restores the unchanged original before send' do
      input = packet
      original = child.values
      allow(Legion::Extensions::Conditioner::Comparator).to receive(:equal?).and_raise(NoMethodError, 'broken comparison')
      expect { runner.check(**input) }.to raise_error(NoMethodError, /broken comparison/)
      expect(child.values).to eq(original)
      expect(sends).to be_empty
    end

    it 'requires data and a matching original, even for queue retries or an explicit route' do
      input = packet
      expect(Legion::Extensions::Conditioner::Condition).not_to receive(:new)
      allow(runner).to receive(:data_connected?).and_return(false)
      expect(runner.check(**input)).to include(success: false, valid: false, status: 'task.blocked', task_id: 12, reason: :stage_storage_unavailable)
      allow(runner).to receive(:data_connected?).and_return(true)
      expect(runner.send_task(**options.slice(:task_id, :function, :runner_routing_key))).to include(status: 'task.blocked')
      [input.except(:task_protocol_version), input.except(:task_id), input.merge(task_id: 71), input.merge(args: { extra: true }),
       input.merge(conditions: '{"all":[]}'), input.merge(principal_id: 'other'), input.merge(tenant_id: 'other'),
       input.merge(runner_routing_key: 'elsewhere'), input.merge(entry_binding: saved[:entry_binding])].each do |invalid|
        expect(runner.check(**invalid)).to include(status: 'task.blocked', reason: :stage_identity_mismatch)
      end
      original = saved
      %i[entry_binding relationship_snapshot target_revision].each do |field|
        child.update(payload: Legion::JSON.dump(original.except(field)))
        expect(runner.check(**input)).to include(status: 'task.blocked')
      end
      expect(sends).to be_empty
    end

    it 'holds the original child while the shared models are being rebound' do
      input = packet
      original = child.values
      Legion::Settings.with_overlay(data: { models: { loaded: false } }) do
        expect(runner.check(**input)).to include(status: 'task.blocked', reason: :stage_storage_unavailable, task_id: 12)
      end
      models = Legion::Data::Models.loaded_models
      allow(Legion::Data::Models).to receive(:loaded_models).and_return(models - ['relationship'], models)
      expect(runner.check(**input)).to include(status: 'task.blocked', reason: :stage_storage_unavailable)
      expect(child.values).to eq(original)
      expect(sends).to be_empty
      expect(runner.check(**input)).to include(valid: true, status: 'task.queued')
    end

    it 'rejects conflicting subtask metadata before claiming and still recognizes an original retry after forwarding' do
      input = packet
      original = child.values
      [input.merge(exchange: 'other'), input.merge(type: 'transform'), input.merge(task_protocol_version: 1.0)].each do |conflict|
        expect(runner.check(**conflict)).to include(status: 'task.blocked', reason: :stage_identity_mismatch)
      end
      expect(child.values).to eq(original)
      expect(sends).to be_empty
      original_packet = input.merge(options.slice(:type, :exchange))
      expect(runner.check(**original_packet)).to include(valid: true, status: 'task.queued')
      expect(runner.check(**original_packet)).to include(duplicate: true, status: 'task.queued')
      expect(sends.size).to eq(1)
    end

    it 'rejects a changed registration, delay, admission control or graph with no evaluation' do
      input = packet
      expect(Legion::Extensions::Conditioner::Condition).not_to receive(:new)
      edge = Legion::Data::Model::Relationship[5]
      [[edge, :delay, 4], [edge, :allow_new_chains, true], [edge, :options, '{"engine_options":{}}'],
       [Legion::Data::Model::Function[options[:function_id]], :remote_invocable, false], [Legion::Data::Model::Chain[4], :active, false],
       [Legion::Data::Model::Relationship[6], :active, true],
       [Legion::Data::Model::Runner[options[:runner_id]], :routing_key, 'another']].each do |row, key, value|
        original = row[key]
        row.update(key => value)
        expect(runner.check(**input)).to include(status: 'task.blocked', reason: :stage_route_unavailable)
        row.update(key => original)
      end
      expect(sends).to be_empty
    end

    races = %i[edge parent]
    %w[conditioner.queued task.dispatching].each do |expected_status|
      races.each do |race|
        it "tests the actual #{race} predicate in the #{expected_status} update" do
          input = packet
          original = child.values
          allow(Legion::Data::Model::Task).to receive(:update_bound).and_wrap_original do |write, **args|
            if args[:expected_task][:status] == expected_status
              if race == :edge
                Legion::Data::Model::Relationship[5].update(delay: 1)
              else
                Legion::Data::Model::Task[11].update(results: '{"different":true}')
              end
            end
            write.call(**args)
          end
          expect(Legion::Extensions::Conditioner::Condition).not_to receive(:new) if expected_status == 'conditioner.queued'
          expect(runner.check(**input)).to include(status: 'task.blocked')
          expect(child.values).to eq(original)
          expect(sends).to be_empty
        end
      end
    end

    it 'rejects a substituted binding, parent result or cancelled child without replacing evidence' do
      input = packet
      original = saved
      child.update(payload: Legion::JSON.dump(original.merge(entry_binding: original[:entry_binding].merge(extra: { revision: 8 }))))
      expect(runner.check(**input)).to include(status: 'task.blocked')
      child.update(payload: Legion::JSON.dump(original), cancelled_at: Time.now)
      expect(runner.check(**input)).to include(status: 'task.blocked')
      child.update(cancelled_at: nil)
      Legion::Data::Model::Task[11].update(results: '{"outcome":"different"}')
      expect(runner.check(**input)).to include(status: 'task.blocked')
      expect(sends).to be_empty
    end

    it 'keeps canonical unbound children on the legacy path' do
      original = options.except(:type, :task_id, :exchange, :message_id)
      legacy = { relationship_type: 'chain', child_index: 0, message_type: 'subtask', options: original }
      child.update(payload: Legion::JSON.dump(legacy), bound_submission_key: nil)
      [10, 11].each { |id| Legion::Data::Model::Task[id].update(payload: nil) }
      input = delivery(options: original.merge(task_id: 12))
      expect(Legion::Data::Model::Task).not_to receive(:update_bound)
      expect(runner.check(**input)).to include(success: true, valid: true, status: 'task.queued')
      expect(sends).to contain_exactly(include(route: original[:runner_routing_key]))
      expect(saved).to eq(legacy)
    end

    it 'holds a stripped child of a bound parent even when the outer fields are gone' do
      input = packet
      stripped = { options: options.except(:type, :task_id, :exchange, :message_id), message_type: 'subtask' }
      child.update(payload: Legion::JSON.dump(stripped), bound_submission_key: nil)
      expect(runner.check(**input)).to include(status: 'task.blocked')
      expect(sends).to be_empty
    end

    it 'does not let extra delivery headers replace saved dotted facts or bypass a nonblank mapping' do
      input = delivery(options: stage_fixture(mapping: '$.results.dispatch', results: { outcome: 'refused' }))
      expect(runner.check(**input.except(:transformation))).to include(status: 'task.blocked')
      expect(runner.check(**input, 'results.outcome': 'accepted')).to include(status: 'task.skipped')
      expect(sends).to contain_exactly(include(route: 'task.update'))
    end

    it 'retains omitted blank templates and an already claimed task across a restart' do
      input = delivery(options: stage_fixture(mapping: '').except(:transformation))
      child.update(status: 'task.dispatching', created: Time.now - 86_400)
      Legion::Data.shutdown
      Legion::Data.setup_global
      expect(Legion::Extensions::Conditioner::Condition).not_to receive(:new)
      expect(runner.check(**input)).to include(duplicate: true, status: 'task.dispatching')
      expect(sends).to be_empty
    end

    it 'never reports a result when cancellation beats the conditional settle' do
      input = delivery(options: stage_fixture(results: { outcome: 'refused' }))
      allow(Legion::Data::Model::Task).to receive(:update_matching).and_wrap_original do |write, **args|
        child.update(cancelled_at: Time.now, status: 'task.cancelled')
        write.call(**args)
      end
      expect(runner.check(**input)).to include(success: false, status: 'task.blocked')
      expect(child.values).to include(status: 'task.cancelled', results: nil)
      expect(sends).to be_empty
    end

    it 'holds a winner if the shared database disconnects during evaluation' do
      input = packet
      allow(Legion::Extensions::Conditioner::Comparator).to receive(:equal?).and_wrap_original do |comparison, *args|
        Legion::Data.shutdown
        comparison.call(*args)
      end
      expect(runner.check(**input)).to include(status: 'task.blocked', reason: :stage_storage_unavailable)
      Legion::Data.setup_global
      expect(runner.check(**input)).to include(duplicate: true, status: 'task.dispatching')
      expect(sends).to be_empty
    end

    it 'checks the stored arguments, selected parent item, edge and endpoint commitments independently' do
      input = packet
      original = saved
      args = child[:function_args]
      child.update(function_args: '{"outcome":"different"}')
      expect(runner.check(**input)).to include(reason: :stage_identity_mismatch)
      child.update(function_args: args)
      [original.merge(child_index: 1), original.merge(target_revision: '0' * 64),
       original.merge(relationship_snapshot: original[:relationship_snapshot].merge(allow_new_chains: true))].each do |altered|
        child.update(payload: Legion::JSON.dump(altered))
        expect(runner.check(**input)).to include(status: 'task.blocked')
      end
      expect(sends).to be_empty
    end

    [nil, { fact: 'results.outcome', operator: 'matches', value: '[' }].each do |invalid|
      it "settles a malformed clause after a matching prefix (#{invalid.inspect}) without forwarding" do
        rules = { any: [{ fact: 'results.outcome', operator: 'equal', value: 'accepted' }, invalid] }
        input = delivery(options: stage_fixture(conditions: Legion::JSON.dump(rules)))
        expect(runner.check(**input)).to include(status: 'conditioner.failed', success: false)
        expect(child[:status]).to eq('conditioner.failed')
        expect(sends).to contain_exactly(include(route: 'task.update'))
      end
    end

    it 'restores a pre-send failure, then blocks a changed edge on retry' do
      input = packet
      original = child.values
      allow(Legion::Transport::TenantQuota).to receive(:check_publish).and_raise(Legion::Transport::TenantQuota::QuotaExceededError)
      expect { runner.check(**input) }.to raise_error(Legion::Transport::TenantQuota::QuotaExceededError)
      expect(child.values).to eq(original)
      Legion::Data::Model::Relationship[5].update(allow_new_chains: true)
      expect(runner.check(**input)).to include(reason: :stage_route_unavailable)
      expect(sends).to be_empty
    end

    it 'retains the prepared identity without re-sending after an interrupted recovery write' do
      input = packet
      allow(transport_result).to receive(:call).and_raise(Interrupt)
      allow(Legion::Data::Model::Task).to receive(:update_matching).and_return({ success: false, changed: false, reason: :unavailable })
      expect { runner.check(**input) }.to raise_error(Interrupt)
      Legion::Data.shutdown
      Legion::Data.setup_global
      expect(saved[:conditioner_publication]).to include(status: 'prepared', accepted: nil, message_id: 12)
      expect(runner.check(**input)).to include(duplicate: true, valid: false, status: 'task.queued')
      expect(runner.send_task(**input)).to include(status: 'task.blocked')
      expect(sends.size).to eq(1)
    end

    it 'blocks expired work' do
      input = delivery(options: stage_fixture(deadline: (Time.now - 60).utc.iso8601))
      expect(runner.check(**input)).to include(status: 'task.blocked')
      expect(sends).to be_empty
    end

    it 'restores the original bytes after a definite rejection and accepts the native queue retry' do
      input = packet
      original = child.values
      allow(transport_result).to receive(:call).and_return({ accepted: false, status: :unroutable }, accepted)
      expect { runner.check(**input) }.to raise_error(Legion::Transport::PublishRejected)
      expect(child.values).to eq(original)
      expect(runner.check(**input, routing_key: 'task.conditioner', 'x-retry-count': 1)).to include(valid: true, task_id: 12, status: 'task.queued')
      expect(sends.map { |sent| sent[:body] }).to eq([sends.first[:body]] * 2)
    end

    %i[confirm_timeout spooled failed].each do |failure|
      it "holds #{failure} without another attempt" do
        allow(transport_result).to receive(:call).and_return({ accepted: false, status: failure })
        expect { runner.check(**packet) }.to raise_error(Legion::Transport::PublishRejected)
        expect(child[:status]).to eq('task.unknown')
        expect(saved[:conditioner_publication]).to include(status: failure.to_s, message_id: 12, accepted: nil)
        expect(runner.check(**packet)).to include(status: 'task.unknown', duplicate: true)
        expect(sends.size).to eq(1)
      end
    end

    it 'holds an interruption after publication starts' do
      allow(transport_result).to receive(:call).and_raise(Interrupt)
      expect { runner.check(**packet) }.to raise_error(Interrupt)
      expect(child[:status]).to eq('task.unknown')
      expect(saved[:conditioner_publication]).to include(status: 'interrupted')
      expect(sends.size).to eq(1)
    end

    it 'does not overwrite a consumer that acquired the prepared task before confirmation' do
      allow(transport_result).to receive(:call) do
        child.update(status: 'task.running', payload: Legion::JSON.dump(saved.merge(execution: { attempt_id: 'current' })))
        { accepted: false, status: :confirm_timeout }
      end
      expect { runner.check(**packet) }.to raise_error(Legion::Transport::PublishRejected)
      expect(runner.check(**packet)).to include(duplicate: true, status: 'task.running')
      expect(saved[:execution]).to eq(attempt_id: 'current')
      expect(sends.size).to eq(1)
    end
  end
end
