# frozen_string_literal: true

require 'spec_helper'
require 'legion/extensions/conditioner/runners/conditioner'

RSpec.describe Legion::Extensions::Conditioner::Runners::Conditioner do
  let(:runner) do
    Class.new do
      include Legion::Extensions::Conditioner::Runners::Conditioner

      def task_update(_task_id, _status, results:, **); end

      def generate_task_log(**); end

      def data_connected?
        false
      end
    end.new
  end
  let(:conditions) { { all: [{ fact: 'allowed', operator: 'is_true' }] } }
  let(:published) { [] }
  let(:published_routes) { [] }
  let(:published_exchanges) { [] }

  before do
    [Legion::Transport::Messages::SubTask, Legion::Transport::Messages::Task].each do |type|
      allow(type).to receive(:new).and_wrap_original do |original, **options|
        original.call(**options).tap do |message|
          allow(message).to receive(:publish!) do
            published << message.message
            published_routes << message.routing_key
            published_exchanges << message.publish_exchange_name
            { accepted: true, status: :accepted }
          end
        end
      end
    end
  end

  it 'keeps its registered runner surface limited to the existing operations' do
    expect(described_class.public_instance_methods(false).sort).to eq(%i[check send_task])
  end

  it 'skips rejection without constructing a downstream task' do
    expect(runner).to receive(:task_update).with(7, 'task.skipped', results: include(valid: false)).once
    result = runner.check(conditions: conditions, task_id: 7, allowed: false)
    expect(result).to include(success: true, valid: false, status: 'task.skipped', explanation: include(valid: false))
    expect(published).to be_empty
    expect(Legion::Transport::Messages::SubTask).not_to have_received(:new)
  end

  it 'rejects malformed rules rather than dispatching success' do
    expect(runner).to receive(:task_update).with(11, 'conditioner.failed', results: include(success: false)).once
    result = runner.check(conditions: { all: [{ fact: 'allowed', operator: 'unknown' }] }, task_id: 11, allowed: true)
    expect(result).to include(success: false, status: 'conditioner.failed')
    expect(published).to be_empty
  end

  it 'fails when no usable downstream route exists' do
    result = runner.check(conditions: conditions, allowed: true, runner_routing_key: ' ', transformation: '')
    expect(result).to include(success: false, status: 'conditioner.failed')
    expect(result[:error]).to match(/routing key/)
    expect(published).to be_empty
  end

  it 'forwards a passing task without completing or queuing the eventual target early' do
    expect(runner).not_to receive(:task_update)
    result = runner.check(conditions: conditions, allowed: true, function: 'run', runner_routing_key: 'example.run', task_id: 8, results: { x: 3 })
    expect(result).to include(success: true, valid: true, status: 'task.queued')
    expect(published.first).to include(task_id: 8, function: 'run', args: { x: 3 })
    expect(published_routes).to eq(['example.run'])
    expect(published_exchanges).to eq(['example'])
  end

  it 'records only a bounded decision summary for requested debug on an existing task' do
    expect(runner).not_to receive(:task_update)
    expect(Legion::Extensions::Conditioner::Comparator).to receive(:true?).twice.and_call_original
    [8, '8'].each do |task_id|
      expect(runner).to receive(:generate_task_log).with(
        task_id: 8, function: 'check', runner_class: 'Legion::Extensions::Conditioner::Runners::Conditioner',
        valid: true, explanation: { group: :all, clauses: 1, visited_clauses: 1, matching_clauses: 1 }
      ).once
      result = runner.check(conditions: conditions, allowed: true, function: 'run', runner_routing_key: 'example.run',
                            task_id: task_id, debug: true, results: { record: 'business data excluded from logs' })
      expect(result).to include(valid: true, task_id: task_id, status: 'task.queued')
    end
    expect(published.size).to eq(2)
  end

  it 'logs a rejected decision without adding another status write or downstream task' do
    expect(runner).to receive(:generate_task_log).with(
      task_id: 9, function: 'check', runner_class: 'Legion::Extensions::Conditioner::Runners::Conditioner',
      valid: false, explanation: { group: :all, clauses: 1, visited_clauses: 1, matching_clauses: 0 }
    ).once
    expect(runner).to receive(:task_update).with(9, 'task.skipped', results: include(valid: false)).once
    expect(runner.check(conditions: conditions, task_id: 9, debug: true, allowed: false)).to include(valid: false, status: 'task.skipped')
    expect(published).to be_empty
  end

  it 'does not log without opt-in and a positive native task identity' do
    expect(runner).not_to receive(:generate_task_log)
    [nil, false, true, 0, -1, 'bad', '8junk', 1.5].each do |task_id|
      runner.check(conditions: conditions, allowed: true, function: 'run', runner_routing_key: 'example.run',
                   task_id: task_id, debug: true)
    end
    [nil, false].each do |debug|
      runner.check(conditions: conditions, allowed: true, function: 'run', runner_routing_key: 'example.run', task_id: 8, debug: debug)
    end
    runner.check(conditions: conditions, allowed: true, function: 'run', runner_routing_key: 'example.run', debug: true, args: { task_id: 8 })
  end

  it 'does not publish work or another status if requested debug logging raises' do
    allow(runner).to receive(:generate_task_log).and_raise(IOError, 'log unavailable')
    expect(runner).not_to receive(:task_update)
    expect do
      runner.check(conditions: conditions, allowed: true, function: 'run', runner_routing_key: 'example.run', task_id: 8, debug: true)
    end.to raise_error(IOError, 'log unavailable')
    expect(published).to be_empty
  end

  it 'preserves the published missing-all and scalar-any manual dispatch decisions' do
    pass = runner.check(conditions: conditions, function: 'run', runner_routing_key: 'example.run', task_id: 17)
    expect(pass).to include(success: true, valid: true, status: 'task.queued', task_id: 17)
    expect(published.size).to eq(1)
    expect(published.first).to include(task_id: 17, function: 'run')
    expect(runner).to receive(:task_update).with(18, 'task.skipped', results: include(valid: false)).once
    skip = runner.check(conditions: { any: [{ fact: 'enabled', operator: 'is_true' }] }, enabled: 0,
                        function: 'run', runner_routing_key: 'example.run', task_id: 18)
    expect(skip).to include(success: true, valid: false, status: 'task.skipped', task_id: 18)
    expect(published.size).to eq(1)
  end

  it 'keeps manual short-circuit effects and debug receipts limited to visited rules' do
    expect(Legion::Extensions::Conditioner::Comparator).to receive(:equal?).twice.and_call_original
    expect(runner).to receive(:task_update).with(17, 'task.skipped', results: include(valid: false)).once
    [[:any, true, true], [:all, false, false]].each do |group, value, verdict|
      expect(runner).to receive(:generate_task_log).with(
        task_id: 17, function: 'check', runner_class: 'Legion::Extensions::Conditioner::Runners::Conditioner',
        valid: verdict, explanation: { group: group, clauses: 2, visited_clauses: 1, matching_clauses: verdict ? 1 : 0 }
      ).once
      result = runner.check(conditions: { group => [{ fact: 'enabled', operator: 'equal', value: true }, nil] },
                            enabled: value, task_id: 17, parent_id: 16, master_id: 15, chain_id: 4, relationship_id: 5,
                            function: 'run', runner_routing_key: 'example.run', args: { x: 1 }, debug: true)
      expect(result).to include(success: true, valid: verdict, task_id: 17)
      expect(result[:explanation]).to include(clauses: 2, visited_clauses: 1)
      expect(result[:explanation][:rules].size).to eq(1)
    end
    expect(published.size).to eq(1)
    expect(published.first).to include(task_id: 17, parent_id: 16, master_id: 15, chain_id: 4, relationship_id: 5, function: 'run', args: { x: 1 })
  end

  it 'does not publish or hide a malformed rule when the decision reaches it' do
    expect(runner).not_to receive(:task_update)
    expect(runner).not_to receive(:generate_task_log)
    expect do
      runner.check(conditions: { all: [nil] }, task_id: 17, debug: true, function: 'run', runner_routing_key: 'example.run')
    end.to raise_error(NoMethodError)
    expect(published).to be_empty
  end

  it 'keeps disabled or unsupported controls fail-closed even after a matching prefix' do
    [
      { all: [{ fact: 'allowed', operator: 'unsupported_operator' }] },
      { any: [{ fact: 'allowed', operator: 'is_true' }, { fact: 'allowed', operator: 'unsupported_operator' }] },
      {}, { all: [], any: [] }
    ].each do |rules|
      expect(runner.check(conditions: rules, allowed: true, function: 'run', runner_routing_key: 'example.run'))
        .to include(success: false, valid: false, status: 'conditioner.failed')
    end
    Legion::Settings[:extensions][:conditioner][:allowed_operators][:is_true] = false
    expect(runner.check(conditions: conditions, allowed: true, function: 'run', runner_routing_key: 'example.run'))
      .to include(success: false, valid: false, status: 'conditioner.failed')
    expect(published).to be_empty
  end

  it 'does not execute an engine and preserves its opaque name only for a passing handoff' do
    rejected = runner.check(conditions: conditions, allowed: false, function: 'run', transformation: '{}', engine: 'unsupported_engine')
    expect(rejected).to include(valid: false, status: 'task.skipped')
    expect(published).to be_empty
    accepted = runner.check(conditions: conditions, allowed: true, function: 'run', transformation: '{}', engine: 'unsupported_engine')
    expect(accepted).to include(valid: true, status: 'transformer.queued')
    expect(published.size).to eq(1)
    expect(published.first).to include(engine: 'unsupported_engine', transformation: '{}', function: 'run')
  end

  it 'forwards explicit legacy checks and sends with or without task IDs and no connected data' do
    Legion::Settings[:extensions][:conditioner].delete(:consent_tiers)
    [nil, 12].each do |id|
      options = { task_id: id, function: 'run', runner_routing_key: 'example.run', results: { value: 2 } }.compact
      expect(runner.check(conditions: conditions, allowed: true, **options)).to include(valid: true, task_id: id, status: 'task.queued')
      expect(runner.send_task(**options)).to include(success: true, task_id: id, status: 'task.queued')
    end
    expect(published.map { |body| body[:task_id] }).to eq([nil, nil, 12, 12])
    expect(published).to all(include(args: { value: 2 }))
    expect(Legion::Extensions::Conditioner::Client.new.evaluate(conditions: conditions, values: { allowed: true })).to include(valid: true)
  end

  it 'uses the full generated exchange and explicit arguments without a database' do
    route = 'lex.example.runners.worker.run'
    runner.check(conditions: conditions, allowed: true, function_id: 14, function: 'run', runner_routing_key: route, args: { x: 1 }, results: { x: 2 })
    expect(published_exchanges).to eq(['lex.example'])
    expect(published_routes).to eq([route])
    expect(published.first).to include(args: { x: 1 })
  end

  it 'uses Dynamic with the registered route and explicit arguments for a connected target' do
    allow(runner).to receive(:data_connected?).and_return(true)
    route = 'lex.example.runners.worker.run'
    message = instance_double(Legion::Transport::Messages::Dynamic)
    expect(Legion::Transport::Messages::Dynamic).to receive(:new).with(hash_including(function_id: 14, routing_key: route, args: { x: 1 })).and_return(message)
    expect(message).to receive(:publish!).and_return({ accepted: true, status: :accepted })
    result = runner.check(conditions: conditions, allowed: true, function_id: 14, runner_routing_key: route, args: { x: 1 })
    expect(result).to include(success: true, valid: true, status: 'task.queued')
  end

  it 'uses canonical transform routing, queued status and metadata' do
    result = runner.check(conditions: conditions, allowed: true, function: 'run', transformation: '{}', correlation_id: 'stage-correlation')
    expect(result).to include(success: true, status: Legion::Transport::Task::Protocol::STATUSES.fetch(:transformer_queued))
    expect(published.first).to include(transformation: '{}', correlation_id: 'stage-correlation')
    expect(published_routes).to eq([Legion::Transport::Task::Protocol::ROUTES.fetch(:transform)])
  end

  it 'routes structured templates through Transformer without dispatching the raw arguments' do
    templates = [{ x: 1 }, [{ x: 2 }]]
    templates.each do |template|
      result = runner.check(conditions: conditions, allowed: true, function: 'run', transformation: template, runner_routing_key: 'example.run')
      expect(result).to include(success: true, status: 'transformer.queued')
    end
    expect(published.map { |message| message[:transformation] }).to eq(templates)
    expect(published_routes).to all(eq('task.subtask.transform'))
  end

  it 'does not skip a malformed transformation and send untransformed work' do
    result = runner.check(conditions: conditions, allowed: true, function: 'run', transformation: 7, runner_routing_key: 'example.run')
    expect(result).to include(success: false, status: 'conditioner.failed')
    expect(published).to be_empty
  end

  it 'propagates a persistence failure without attempting another status write' do
    failure = IOError.new('persistence unavailable')
    expect(runner).to receive(:task_update).once.and_raise(failure)

    expect { runner.check(conditions: conditions, task_id: 9, allowed: false) }
      .to raise_error(IOError) { |error| expect(error).to equal(failure) }
  end

  it 'propagates programming errors unchanged instead of acknowledging a failed check' do
    failure = NoMethodError.new('broken comparator')
    allow(Legion::Extensions::Conditioner::Comparator).to receive(:true?).and_raise(failure)
    expect(runner).not_to receive(:task_update)
    expect { runner.check(conditions: conditions, task_id: 9, allowed: true) }
      .to raise_error(NoMethodError) { |error| expect(error).to equal(failure) }
    expect(published).to be_empty
  end

  it 'propagates a calling convention error during handoff' do
    allow(runner).to receive(:send_task).and_raise(ArgumentError, 'invalid keyword')
    expect(runner).not_to receive(:task_update)
    expect { runner.check(conditions: conditions, task_id: 9, allowed: true) }.to raise_error(ArgumentError, 'invalid keyword')
  end

  it 'propagates a rejected status publication without trying to publish again' do
    expect(runner).to receive(:task_update).once.and_return({ accepted: false, status: :unroutable })
    expect { runner.check(conditions: conditions, task_id: 9, allowed: false) }.to raise_error(Legion::Transport::PublishRejected)
  end

  it 'does not turn a rejected publication into a successful stage or terminal task failure' do
    rejection = Legion::Transport::PublishRejected.new(result: { accepted: false, status: :unroutable })
    allow(Legion::Transport::Messages::Task).to receive(:new).and_wrap_original do |original, **options|
      original.call(**options).tap { |message| allow(message).to receive(:publish!).and_raise(rejection) }
    end
    expect(runner).not_to receive(:task_update)
    expect do
      runner.check(conditions: conditions, allowed: true, function: 'run', runner_routing_key: 'example.run', task_id: 10)
    end.to raise_error(Legion::Transport::PublishRejected)
  end
end
