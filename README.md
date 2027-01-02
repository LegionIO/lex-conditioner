# lex-conditioner

Conditional rule engine for [LegionIO](https://github.com/LegionIO/LegionIO). Evaluates JSON-based rules against task payloads to determine whether downstream tasks should execute, enabling branching logic in task chains.

## Installation

```bash
gem install lex-conditioner
```

Or add to your Gemfile:

```ruby
gem 'lex-conditioner'
```

## Standalone Client

Use the conditioner without the full LegionIO framework:

```ruby
require 'legion/extensions/conditioner/client'

client = Legion::Extensions::Conditioner::Client.new

result = client.evaluate(
  conditions: { all: [
    { fact: 'response.code', operator: 'greater_or_equal', value: 200 },
    { fact: 'response.code', operator: 'less_than', value: 300 }
  ] },
  values: { response: { code: 200, body: 'OK' } }
)

result[:valid]       # => true
result[:explanation] # => { valid: true, group: :all, rules: [...] }
```

Hash conditions retain the existing JSON normalization, including symbolic fact and operator values supplied by Ruby callers.

The explanation includes per-rule results with actual values:

```ruby
result[:explanation][:rules]
# => [
#   { fact: "response.code", operator: "greater_or_equal", value: 200, actual: 200, result: true },
#   { fact: "response.code", operator: "less_than", value: 300, actual: 200, result: true }
# ]
```

### Direct Ruby callers

Existing options hashes and positional comparator calls continue to work alongside keyword calls.

```ruby
rules = { all: [{ fact: 'status', operator: 'equal', value: 200 }] }
values = { 'status' => 200 }
options = { conditions: rules, values: values, type: 'json' }
check = Legion::Extensions::Conditioner::Condition.new(options)
check.valid?                                      # => true
check.evaluate_rule(rules[:all].first)            # => true
check.explain_test                                # => { valid: true, group: :all, rules: [...] }
Legion::Extensions::Conditioner::Comparator.equal?('status', 200, values) # => true
```

`Condition.new(**options)` and `Comparator.equal?(fact: 'status', value: 200, values: values)` use the same rules. Direct `Comparator.true?` and leaf `Condition#evaluate_rule` calls retain the original fact, including `nil`, `false` and nonboolean values. Published decisions are preserved: `all` stops on literal `false`; `any` stops on literal `true`. Consequently a missing `is_true` fact passes `all`, while `0` or a String does not satisfy `any`. The historical full explanation uses Ruby truthiness and can disagree with `valid?`; consumers must use the authoritative `valid` field, not `explanation[:valid]`. One shared evaluator preserves those views. Explicit public calls retain their independent first-call/memoization behavior, including mutable fact references; the Client obtains both views in one local result operation without reevaluating a predicate.

## Condition Format

Rules use `all`/`any` grouping with `fact`/`operator`/`value` entries. Facts use dot notation for nested keys.

For runner calls, use one `all` or `any` array per group. Each rule needs a nonempty string `fact`, a supported enabled `operator`, and a `value` for binary operators only. Runners validate the group and Hash rule configuration before dispatch, including unvisited Hash branches. Bound deliveries require every clause to be an object and every `matches` pattern to compile. An invalid pattern settles the child as `conditioner.failed` even if an earlier `any` clause matches.

Standalone `Condition` traversal and `Client#evaluate` preserve the published 0.3.5 fold even for permissive inputs. An unknown operator returns a nil leaf, which can let an `all` group pass. Mixed top-level groups use the first recognized group for the decision. Inside a rule, `all` takes precedence over `any`. An empty root returns the empty Hash from `validate_test` and raises during full diagnostics. Use `condition.validate_configuration!` to check runner configuration before using a standalone verdict to start work. Explicitly disabled operators remain disabled on every path.

Decision traversal short-circuits. A requested full explanation visits the remaining rules and preserves native errors from malformed nil/String/Array branches or invalid comparisons; it does not manufacture a pass, skip or empty explanation. `Client#evaluate` requests both views, so it can raise during diagnostics after a short-circuited decision. Invalid JSON retains its native parse error.

Empty `all` is true and empty `any` is false. A missing dotted fact is `nil`. Published lookup flattens containers into dotted leaves rather than exposing an Array/Hash as the container fact. Use `items.0.active` for the first array element’s active flag. Direct Comparator calls still accept collection values. String and symbol input keys produce the same dotted leaves.

```json
{
  "all": [
    { "fact": "response.code", "operator": "greater_or_equal", "value": 200 },
    { "any": [
      { "fact": "action", "operator": "equal", "value": "opened" },
      { "fact": "action", "operator": "equal", "value": "reopened" }
    ]}
  ]
}
```

## Operators

### Binary (require `fact` + `value`)

| Operator | Description |
|----------|-------------|
| `equal` | Exact equality |
| `not_equal` | Inequality |
| `greater_than` | Numeric greater than |
| `less_than` | Numeric less than |
| `greater_or_equal` | Numeric greater than or equal |
| `less_or_equal` | Numeric less than or equal |
| `between` | Value within range (value is `[min, max]`) |
| `contains` | String contains substring |
| `starts_with` | String starts with prefix |
| `ends_with` | String ends with suffix |
| `matches` | String matches regex pattern |
| `in_set` | Value is in the given array |
| `not_in_set` | Value is not in the given array |
| `size_equal` | Collection/string size equals value |

### Unary (require `fact` only)

| Operator | Description |
|----------|-------------|
| `nil` | Value is nil |
| `not_nil` | Value is not nil |
| `is_true` | Value is truthy |
| `is_false` | Value is falsy |
| `is_string` | Value is a String |
| `is_array` | Value is an Array |
| `is_integer` | Value is an Integer |
| `empty` | Value is nil or empty |
| `not_empty` | Value is present and not empty |

## Runners

### Conditioner

#### `check(conditions:, **payload)`

Read `valid` to determine whether the condition matched. A successful evaluation can produce a non-match.

| Input | Outcome | Delivery |
| --- | --- | --- |
| Match with a transformation | `transformer.queued` | `SubTask` to `task.subtask.transform` |
| Match with a connected function ID | `task.queued` | `Dynamic` to the target extension using the registered route |
| Match with an explicit function and runner route | `task.queued` | `Task` to the target exchange, including when Data is disconnected |
| Well-formed non-match | `success: true, valid: false, status: 'task.skipped'` | None |
| Invalid rules or missing destination | `success: false, status: 'conditioner.failed'` | None |

The subscription uses `use_runner false` so that only the destination runner can complete the existing invocation. Task generation and relationship expansion stay off. Use a host that checks extension lifecycle admission before direct subscription calls. The host owns acknowledgements and retries. A returned failure Hash is acknowledged. Publication exceptions reach the subscription.

For ordinary unbound work a tracked non-match uses `task_update(task_id, status, results: outcome)`. The installed host owns persistence on this path. Older helpers write only the status when Data is connected. Unexpected programming and persistence errors propagate.

With `debug: true` and a supplied positive integer task ID (or a digit-string representation), the condition stage calls the existing native `generate_task_log` helper. The entry contains the decision, group, total and visited top-level clause counts, and literal-true matches among the visited clauses. It includes no raw facts, arguments, conditions or results, creates no auxiliary task and adds no status update. A task ID nested in business arguments does not enable logging. Manual `check` receipts use visited-only decision metadata under `explanation`, including `clauses` and `visited_clauses`; they do not request the full public diagnostic view merely to build a handoff result.

The forwarding envelope preserves task lineage, principal and tenant context, correlation IDs, deadlines, schema, engine options and business arguments. Nonempty string, hash and array templates go to Transformer. Direct dispatch uses `args` when supplied and otherwise forwards `results` as arguments. The destination receives no consumed `conditions`. For explicit routes such as `lex.example.runners.worker.run`, the exchange is `lex.example`.

#### Bound native deliveries

A worker receiving a native child loads the Task by ID and compares the delivered metadata, rule and inputs with the saved dispatch. The entry binding, relationship snapshot and target revision stay in the Task payload. Neither the routing key nor an ID alone identifies bound work. A queue-name retry can carry the same original packet. Direct `send_task(**opts)` cannot claim or resume bound work.

The guard requires the native protocol version. If the packet includes a type or exchange, it must identify the incoming SubTask and its tenant's task exchange, even on redelivery. Incomplete or stale shared Data bindings return `stage_storage_unavailable` before the claim.

Completed roots and triggers must have active registrations in scope for the task tenant. They can run locally regardless of remote eligibility and need no exchange. A locally run root can store just its `entry_binding` in the payload, with arguments and results in the Task columns and no dispatch or claim markers. The child still needs a complete saved dispatch and a remotely invocable destination with an exchange. These checks apply equally to immediate and delayed deliveries, including those that pass through Transformer.

The guard checks the committed parent result and child index, original arguments, root binding, tenant, cancellation, deadlines, graph revision and registered route. Both the claim from `conditioner.queued` to `task.dispatching` and the final transition use Data's `Task.update_bound` with the original complete graph and immediate parent. This checks what the statement can see. A separate root is also rechecked before preparation. Only the winner evaluates. Delivery headers outside the verified fields cannot supply business facts.

| Observation | Behavior |
| --- | --- |
| Unavailable storage, conflicting identity or changed route | Return `task.blocked` with `stage_storage_unavailable`, `stage_identity_mismatch` or `stage_route_unavailable`. No legacy fallback or downstream publication. |
| Duplicate claim, advanced or terminal task | Return `duplicate: true`, `valid: false` and the observed status. No new evaluation or publication. |
| Non-match or configuration failure | Conditionally store `task.skipped` or `conditioner.failed` with the result, then report via native TaskUpdate. A failed report cannot erase the stored outcome. |
| Pass | Save the exact `dynamic` or `transform` dispatch, preserving the outer commitments. Publish once with mandatory routing, publisher confirms and spooling disabled. |
| Known pre-send failure, nack or unroutable return | Restore the original bytes and `conditioner.queued` only while the same claim or preparation still matches. Propagate for native retry. |
| Timeout, spool response or interrupted publish | Hold the matching preparation as `task.unknown` with publication evidence. Leave an advanced consumer untouched. |

**Recovery limit.** A process death or storage loss can prevent the recovery write. A Task can remain `task.dispatching`, `task.queued` or `transformer.queued`. The saved `conditioner_publication` records the prepared identity and input digest. Preparation alone cannot establish whether a send happened. A successful call returns the native publication receipt and leaves the prepared payload available for destination pickup. Reconcile the original Task against broker and consumer evidence before any manual recovery. Never replay based on age or retry count. Automatic recovery from a hard stop between preparation and confirmation remains unresolved.

The standalone client and explicit routes with or without a Task ID still work without a database connection. Native child envelopes that need storage to distinguish bound and unbound work require Data-backed workers. A verified unbound child retains legacy forwarding without a durable claim. A missing nonblank saved mapping blocks delivery, including when a producer treats a nonblank placeholder as empty.

Keep bound routes inactive until compatible producers, admission-aware hosts, guarded mapping and destination consumers, and shared Data-backed workers are deployed and verified together. Do not mix guarded and unguarded workers on an active bound queue. Check actual broker routing, restart and recovery before activation.

### Additional runners

| Runner | Function | Behavior |
|--------|----------|----------|
| `DomainClassifier` | `classify(conditions:, domain: nil, **payload)` | Returns a requested/default domain on acceptance; configured unclassified label otherwise |
| `ConsentTiers` | `evaluate(conditions:, tier: nil, **payload)` | Returns a configured label on a match; absent/unknown tier uses the first configured label |
| `ConflictResolver` | `resolve(conditions:, competing_conditions: nil, **payload)` | Prefers a matching primary; evaluates the secondary only after primary rejection; malformed evaluated rules fail closed |

These three runners return `task.completed` when they return a classification, tier label or resolution. A well-formed non-match returns `success: true, valid: false, status: 'conditioner.failed'`. Malformed conditions return `success: false`. The installed host owns task persistence and completion events. The older host used with the 0.3.5 baseline marks both matches and non-matches completed regardless of the returned status; newer hosts can interpret runner outcomes. Inspect `valid` and `status` in the returned Hash and verify the installed host before relying on an auxiliary runner to control downstream chaining.

`ConsentTiers#evaluate` retains its existing label-selection contract for registered and external callers. A match returns the requested label when configured, or the first configured label when the tier is absent or unknown; a non-match returns `tier: nil`. These labels do not grant permission or define a universal privilege order. The consuming application owns their meaning. The public `ConsentTiers::TIERS` constant retains the frozen default labels; changing runtime `consent_tiers` settings does not change that constant. Evaluation reads the runtime settings. Ordinary `check`, `send_task`, `Condition` and `Client#evaluate` do not select or interpret consent tiers.

## Configuration

The root extension declares its defaults in `default_settings`. The standalone client and framework runners read live settings under `extensions.conditioner` through the framework settings helper.

| Setting | Default | Purpose |
|---------|---------|---------|
| `allowed_operators` | Boolean map with every supported operator enabled | Set an operator to `false` to explicitly disable it; unknown names/nonboolean permissions are rejected |
| `consent_tiers` | `['tier1', 'tier2', 'tier3']` | Compatibility labels for `ConsentTiers`; the first label is the fallback for an absent/unknown tier |
| `default_domain` / `unclassified_domain` | `'default'` / `'unclassified'` | Domain classification labels |
| `resolutions` | `{primary: 'primary', secondary: 'secondary', none: 'none'}` | Resolution labels, independent of acceptance decisions |

Transport owns the canonical statuses, routes and metadata fields. Publication policy lives in `transport.task_publication`. On the unbound path the host task helper uses the Task model when Data is connected or publishes a TaskUpdate message when disconnected.

Example operator restriction:

```ruby
Legion::Settings[:extensions][:conditioner][:allowed_operators][:matches] = false
```

Use boolean values for operator permissions. A configured `false` survives default registration. Omitted operators keep their defaults.

## Transport

- **Exchange**: `task` (inherits from `Legion::Transport::Exchanges::Task`)
- **Queue**: `task.conditioner`
- **Routing keys**: `task.subtask`, `task.subtask.conditioner`
- **Success-message route**: `task.conditioner.succeeded`

Transport owns these wire names. CI uses released dependencies.

## Requirements

- Ruby >= 3.4
- `legion-data` >= 1.11.29 and `legion-transport` >= 1.4.35
- Bound workers require shared, migrated SQLite or PostgreSQL models and confirmed mandatory publication
- [LegionIO](https://github.com/LegionIO/LegionIO) framework (for AMQP actor mode)
- Standalone Client requires only installed gem dependencies, without loading LegionIO or connecting to a database/broker

## License

MIT
