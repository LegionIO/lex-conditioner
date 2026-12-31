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

Each group has exactly one `all` or `any` key containing an array. Hash rules require a nonempty string `fact`, a supported enabled `operator`, and a `value` for binary operators only. Invalid root/schema shapes and disabled/unsupported operators remain rejected before predicate execution, even in unvisited Hash branches. These explicit controls deliberately differ from permissive 0.3.5 invalid-input results.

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

The subscription calls the condition runner directly. Only the destination runner can complete the destination task. Successful handoffs use `publish!`. A rejected delivery raises `Legion::Transport::PublishRejected` for subscription retry. A tracked non-match updates the destination through `task_update(task_id, status, results: outcome)`. The installed host owns status and result persistence: older task helpers write only the status when Data is connected, while newer helpers can retain `results:` too. Verify the installed host before relying on persisted explanations. Persistence errors and unexpected programming errors propagate. Non-`ConfigurationError` exceptions propagate to the subscription's native retry/rejection policy without another `task_update`; this stage does not manufacture a terminal destination outcome. Requested debug logging records the evaluation summary separately. The 0.3.5 baseline wrote `conditioner.exception` itself.

With `debug: true` and a supplied positive integer task ID (or a digit-string representation), the condition stage calls the existing native `generate_task_log` helper. The entry contains the decision, group, total and visited top-level clause counts, and literal-true matches among the visited clauses. It includes no raw facts, arguments, conditions or results, creates no auxiliary task and adds no status update. A task ID nested in business arguments does not enable logging. Manual `check` receipts use visited-only decision metadata under `explanation`, including `clauses` and `visited_clauses`; they do not request the full public diagnostic view merely to build a handoff result.

The forwarding envelope preserves task lineage, principal and tenant context, correlation IDs, deadlines, schema, engine options and business arguments. Nonempty string, hash and array templates go to Transformer. Direct dispatch uses `args` when supplied and otherwise forwards `results` as arguments. The destination receives no consumed `conditions`. For explicit routes such as `lex.example.runners.worker.run`, the exchange is `lex.example`.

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

Transport owns the canonical statuses, routes and metadata fields. Publication policy lives in `transport.task_publication`. For tracked rejections the host task helper uses the Task model when Data is connected or publishes a TaskUpdate message when disconnected.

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
- [LegionIO](https://github.com/LegionIO/LegionIO) framework (for AMQP actor mode)
- Standalone Client requires only installed gem dependencies, without loading LegionIO or connecting to a database/broker

## License

MIT
