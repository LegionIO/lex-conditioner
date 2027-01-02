# frozen_string_literal: true

require 'tmpdir'

module ConditionerStageExamples
  def with_stage_database(**)
    original = Legion::Settings.loader.settings[:data]
    Dir.mktmpdir('conditioner-') do |directory|
      Legion::Settings.loader.settings[:data] = Legion::Data::Settings.default.merge(
        adapter: 'sqlite', creds: { database: File.join(directory, 'stage.sqlite') },
        dev_mode: true, dev_fallback: false, local: { enabled: false }
      )
      Legion::Data.setup_global
      raise 'shared models unavailable' unless Legion::Settings[:data][:connected]

      yield
    ensure
      Legion::Data.shutdown
    end
  ensure
    Legion::Settings.loader.settings[:data] = original
  end

  def registered_graph(mapping:, conditions:, rules:, local_source:, delay:, source_attributes: {}, destination: {}, **)
    extension = Legion::Data::Model::Extension.create(name: 'example', namespace: 'Example', exchange: destination.fetch(:exchange, 'lex.example'))
    worker = Legion::Data::Model::Runner.create(extension_id: extension.id, name: 'worker', namespace: 'Example::Worker',
                                                queue: 'worker', routing_key: 'lex.example.runners.worker')
    if local_source
      local = Legion::Data::Model::Extension.create(name: 'local', namespace: 'Local', exchange: nil)
      producer = Legion::Data::Model::Runner.create(extension_id: local.id, name: 'source', namespace: 'Local::Source')
    end
    source = Legion::Data::Model::Function.create(runner_id: (producer || worker).id, name: 'produce', remote_invocable: !local_source, **source_attributes)
    action = Legion::Data::Model::Function.create(runner_id: worker.id, name: 'run', remote_invocable: destination.fetch(:remote_invocable, true))
    Legion::Data::Model::Chain.insert(id: 4, name: 'example.workflow')
    Legion::Data::Model::Relationship.insert(id: 5, trigger_id: source.id, action_id: action.id, chain_id: 4, conditions: conditions,
                                             delay: delay, transformation: mapping, engine: mapping && 'jsonpath', options: Legion::JSON.dump(rules))
    # Include a second, inactive member and build the producer's commitment from
    # the named rows independently of the receiver's graph selection.
    Legion::Data::Model::Relationship.insert(id: 6, trigger_id: action.id, action_id: source.id, chain_id: 4, active: false)
    chain = Legion::Data::Model::Chain[4].values.except(:created, :updated)
    edges = Legion::Data::Model::Relationship.where(chain_id: 4).order(:id).all.map { |row| row.values.except(:created, :updated) }
    functions = [source, action].map { |row| row.values.except(:created, :updated, :embedding, :embedding_vector) }
    { chain: chain, relationships: edges, functions: functions,
      runners: [worker, producer].compact.map { |row| row.values.except(:created, :updated) },
      extensions: [extension, local].compact.map { |row| row.values.except(:created, :updated) } }
  end

  def stage_fixture(mapping: nil, conditions: nil, results: nil, deadline: nil, local_source: false, delay: 0, **registration)
    results ||= { outcome: 'accepted', dispatch: { value: 2 } }
    conditions ||= Legion::JSON.dump({ all: [{ fact: 'results.outcome', operator: 'equal', value: 'accepted' }] })
    rules = mapping ? { engine_options: { strict: true }, schema: { type: 'object' } } : {}
    graph = registered_graph(mapping: mapping, conditions: conditions, rules: rules, local_source: local_source, delay: delay, **registration)
    chain = graph[:chain]
    source, action = graph[:functions]
    worker = graph[:runners].first
    tenant = 'tenant-1'
    revision = Legion::Data::Model::Task.idempotency_key_for({ tenant_id: tenant, graph: graph })
    target = Legion::Data::Model::Task.idempotency_key_for({ function: action, runner: graph[:runners].first, extension: graph[:extensions].first })
    binding = { chain_id: 4, chain_name: chain[:name], root_function_id: source[:id], tenant_id: tenant, scope_kind: 'workflow',
                scope_ref: 'example', graph_revision: revision, request_revision: 2, request_digest: 'a' * 64, extra: { revision: 7 } }
    args = { limit: 2 }
    parent = { function_id: source[:id], status: 'task.completed', tenant_id: tenant, function_args: Legion::JSON.dump(args),
               results: Legion::JSON.dump(results), payload: Legion::JSON.dump({ entry_binding: binding, message_type: 'dynamic', options: { args: args } }) }
    if local_source
      Legion::Data::Model::Task.insert(**parent, id: 11, payload: Legion::JSON.dump({ entry_binding: binding }))
    else
      Legion::Data::Model::Task.insert(**parent, id: 10, depth: 0)
      Legion::Data::Model::Task.insert(**parent, id: 11, parent_id: 10, master_id: 10, depth: 1)
    end
    options = {
      task_id: 12, parent_id: 11, master_id: 10, chain_id: 4, relationship_id: 5, function_id: action[:id], runner_id: worker[:id],
      function: 'run', runner_class: worker[:namespace], runner_routing_key: 'lex.example.runners.worker.run',
      trigger_function_id: source[:id], trigger_runner_id: source[:runner_id], tenant_id: tenant, source: 'scheduler',
      principal_id: 'alice', principal_type: 'user', worker_id: 'worker-1', originating_principal_id: 'originator', originating_principal_type: 'user',
      correlation_id: 'correlation-1', message_id: 12, depth: 2, debug: false, deadline_at: deadline,
      schedule_id: 8, occurrence_id: 'occurrence-1', definition_version: 3,
      transformation: mapping, engine: mapping && 'jsonpath', conditions: conditions, **rules,
      results: results, args: results, function_args: args, type: 'subtask', routing_key: 'task.subtask.conditioner', exchange: 'task'
    }.compact
    options = options.except(:source, :schedule_id, :occurrence_id, :definition_version).merge(master_id: 11, depth: 1, correlation_id: 11) if local_source
    payload = { entry_binding: binding, relationship_snapshot: graph[:relationships].first, relationship_type: 'chain', child_index: 0, target_revision: target,
                message_type: 'subtask', options: options, publication: { prior: 'evidence' } }
    key = Legion::Data::Model::Task.idempotency_key_for('task:11:relationship:5:child:0')
    Legion::Data::Model::Task.insert(id: 12, status: 'conditioner.queued', payload: Legion::JSON.dump(payload), function_args: Legion::JSON.dump(results),
                                     tenant_id: tenant, parent_id: 11, master_id: options[:master_id], relationship_id: 5, depth: options[:depth],
                                     task_delay: delay, function_id: action[:id], idempotency_key: key, bound_submission_key: key)
    options
  end

  def delivery(options:, **)
    message = Legion::Transport::Messages::SubTask.new(**options.except(:exchange))
    body = Legion::JSON.load(message.encode_message)
    headers = Legion::JSON.load(Legion::JSON.dump(message.headers))
    body.merge(headers, routing_key: message.routing_key)
  end

  def child(**)
    Legion::Data::Model::Task[12]
  end

  def saved(**)
    Legion::JSON.load(child[:payload])
  end
end
