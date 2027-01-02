# Changelog

## [0.4.11] - 2027-01-01

### Fixed
- Allow a registered source that ran locally to trigger a bound condition regardless of its remote eligibility. Accept a binding-only root without dispatch or claim markers. Keep remote invocation and exchange checks on the destination for both immediate and delayed delivery.

## [0.4.10] - 2027-01-01

### Fixed
- Reject invalid `matches` patterns anywhere in a bound condition before dispatch, including clauses skipped by an earlier match. Preserve standalone and unbound rule traversal.

## [0.4.9] - 2027-01-01

### Fixed
- Return `stage_storage_unavailable` when shared Data models are incomplete or bound to a stale connection. Leave the original child untouched.
- Reject conflicting native SubTask type, exchange or protocol version before evaluation. Recognize the original delivery after the saved dispatch advances.

## [0.4.8] - 2026-12-31

### Fixed
- Claim a bound condition delivery once and compare the complete saved Task, parent and registered graph again when preparing its native handoff. Persist the next dispatch before publication. Preserve the original binding, lineage, inputs and destination ownership.
- Store skips and configuration failures conditionally. Restore only a definite failed send for retry and hold uncertain sends for reconciliation. Preserve unbound and explicit-route forwarding.
- Restore the published public rule traversal for permissive inputs while keeping runner configuration checks and explicit operator restrictions. Keep positional Condition and Comparator calls.

### Changed
- Require legion-data 1.11.29 and legion-transport 1.4.35 or later. Standalone evaluation still needs no connected services.
- Compile SQLite against the Ruby 4.1 preview ABI for the native model tests.

## [0.4.7] - 2026-12-31

### Fixed
- Read operator controls directly through the native settings helper on every public operation, including successive overlays on an existing condition. Remove private implementation methods while keeping helpers outside the registered runner surface and retaining positional public interfaces.
- Add bounded native decision, handoff and release logging without logging business facts or changing task status ownership. Preserve genuine publication failures.
- Stop Docker publication after a failed command, resolve release paths independently of the working directory, and install the exact checkout version in its image. Copy only the version file into the image build instead of the full working tree.

## [0.4.6] - 2026-12-31

### Fixed
- Restore published 0.3.5 verdicts for supported rules: `all` rejects only literal false, `any` accepts only literal true, and fact lookup retains dotted leaves. Raw public rule results and full diagnostic results retain their historical distinction.
- Share one lazy evaluator across decision and diagnostic views, reuse predicate results within a single operation while preserving independent explicit public calls, and preserve genuine errors when a requested view reaches malformed input. The standalone client still requests the full explanation; manual handoff receipts and debug summaries do not force unvisited branches.
- Retain schema, invalid-root and disabled/unsupported-operator rejections, including unvisited Hash branches. These explicit controls remain intentional differences from permissive 0.3.5 invalid-input behavior.
- Preserve current native task identity, transport handoffs and error visibility. Decision receipts now identify visited clause counts; no new evaluator modes, caller rewrites or auxiliary task updates are introduced.

## [0.4.5] - 2026-12-31

### Fixed
- Restore opt-in native TaskLog evidence for condition decisions with a supplied positive task ID. Record only validity, group and top-level clause counts; exclude raw facts, arguments and results. Logging does not create tasks or add status updates.

## [0.4.4] - 2026-12-31

### Fixed
- Restore the public frozen `ConsentTiers::TIERS` constant from the single default tier list. Runtime tier settings remain independently configurable and continue to control evaluation.

## [0.4.3] - 2026-12-31

### Fixed
- Restore the standalone client's existing JSON normalization of Hash conditions, preserving symbolic fact and operator values accepted before this release.

## [0.4.2] - 2026-12-31

### Fixed
- Preserve raw leaf predicate results from the public `Condition#evaluate_rule`, including nil and truthy nonboolean values. Rule explanations and group decisions still use the same validated calculation and normalized Boolean results.

## [0.4.1] - 2026-12-31

### Changed
- Declare the condition subscription's existing manual dispatch, task generation and relationship-check flags through the native actor DSL.

## [0.4.0] - 2026-12-23

### Fixed
- Keep the 0.3.5 options hash, positional comparator arguments, public condition traversal methods and operator lists. Keyword calls use the same evaluation logic. The standalone client still returns `valid` and `explanation`.
- Evaluate every branch before dispatch. A missing truthy fact evaluates to false. Nested groups, indexed array entries, and collection facts agree with their explanations.
- Record a valid non-match as `task.skipped` through the host's `task_update(task_id, status, results: ...)`. A malformed condition or missing route fails without dispatch. Rejected publications and persistence errors propagate for retry.
- Send transformations through `task.subtask.transform`. Send direct work to the destination exchange with its registered route, business arguments, identity, and task lineage. Only execution at the destination can complete that task.
- Run the condition check directly from its subscription. A successful handoff no longer produces a failed execution event for a queued task.
- Return `task.completed` from successful domain classification, tier evaluation and conflict resolution. The installed host owns persisted task status and completion events; callers can inspect `valid` and `status` in the returned Hash. Older hosts may mark a non-match completed regardless of that outcome.
- Report malformed conditions as configuration errors. Unexpected programming failures reach the subscription's error handler and cannot be acknowledged as normal results.
- Evaluate competing conditions only after a primary rejection. A malformed unused alternative cannot override the primary.

### Changed
- Describe consent tiers as compatibility labels with the existing absent/unknown-label fallback; permission and label interpretation remain with the consumer.
- Distinguish evaluation from matching. Runners return `success: true, valid: false` for a well-formed non-match and `success: false` on errors. Core persists auxiliary runner invocations. The condition stage records rejected destination tasks.
- Reject unknown operators, malformed groups, and invalid comparisons with `Legion::Extensions::Conditioner::ConfigurationError` during evaluation. Disable individual operators in `extensions.conditioner.allowed_operators`. Defaults for tiers, domains, and resolutions live in `default_settings`.
- Use released `legion-settings` 1.4.5 or later and `legion-transport` 1.4.32 or later. Standalone evaluation needs no host, database, or broker.

## [0.3.5] - 2026-04-13

### Added
- `:engine` to `send_task` whitelist — conditioner now forwards the engine field from the relationship hash to the downstream SubTask message

## [0.3.4] - 2026-03-30

### Added
- Specs for DomainClassifier (12 examples), ConsentTiers (11 examples), and ConflictResolver (17 examples)

### Fixed
- DomainClassifier now emits `conditioner.failed` status on invalid classifications
- ConflictResolver `valid:` field now reflects the actual resolution outcome
- Collapsed Lint/DuplicateBranch offense in ConflictResolver

## [0.3.3] - 2026-03-30

### Changed
- update to rubocop-legion 0.1.7, resolve all offenses

## [0.3.2] - 2026-03-27

### Changed
- Replace prior pattern of `log.error '...had an exception'` followed by `log.warn e.message` and `log.warn e.backtrace` with a single `log.log_exception(e, component_type: :runner)` call for structured exception events
- Update runner spec to assert `log_exception` is called with an explicit logger double instead of `receive_message_chain`; update example description to match asserted behaviour

## [0.3.1] - 2026-03-22

### Changed
- Migrated to sub-gem helpers (Tier 1): added runtime dependencies on legion-cache >= 1.3.11, legion-crypt >= 1.4.9, legion-data >= 1.4.17, legion-json >= 1.2.1, legion-logging >= 1.3.2, legion-settings >= 1.3.14, legion-transport >= 1.3.9
- Replaced direct `Legion::Logging` calls in runner with `log` helper method via `Helpers::Lex` (includes `Legion::Logging::Helper`)
- Updated spec_helper to use real sub-gem helpers with `Helpers::Lex` module and actor stubs; removed inline Legion::Logging and Legion::JSON stubs
- Updated runner spec to remove framework stubs covered by spec_helper; added scoped `Helpers::Task`, `Transport::Messages::SubTask`, and `Exception::MissingArgument` stubs

## [0.3.0] - 2026-03-17

### Added
- 14 new operators: `greater_than`, `less_than`, `greater_or_equal`, `less_or_equal`, `between` (numeric); `contains`, `starts_with`, `ends_with`, `matches` (string); `in_set`, `not_in_set`, `empty`, `not_empty`, `size_equal` (collection) — 23 total
- Structured condition explanation via `Condition#explain` returning per-rule results with `fact`, `operator`, `value`, `actual`, and `result`
- Standalone `Client` class for framework-independent evaluation
- SimpleCov coverage reporting
- Modern packaging: grouped test dependencies, `require_relative` in gemspec, `rubocop-rspec`

### Fixed
- `Comparator.false?` returning `nil` instead of `false` for truthy values
- Typo `funciton_id` corrected to `function_id` in runner `send_task` whitelist

## [0.2.5] - 2026-03-13

### Added
- Initial release
