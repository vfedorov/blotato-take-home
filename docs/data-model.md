# Data model and publishing

The [PostgreSQL schema](../examples/schema.sql) uses a globally unique connected account ID. The existing account service owns the mapping to a tenant, platform and credentials. Authorize every management request against that mapping. Resolve webhook accounts from the trusted integration.

```mermaid
erDiagram
    AUTOMATIONS ||--o{ AUTOMATION_VERSIONS : publishes
    AUTOMATION_VERSIONS ||--o{ RUNS : defines
    INBOUND_EVENTS ||--o| RUNS : triggers
    RUNS o|--o{ INBOUND_EVENTS : receives
    RUNS ||--o{ OUTBOUND_ACTIONS : schedules
    OUTBOUND_ACTIONS ||--o{ DEAD_LETTERS : records
```

| Relation | Responsibility | Important invariant |
| --- | --- | --- |
| automations | Account, priority and active version | A null pointer stops new admissions |
| automation_versions | Immutable JSON definition | Version belongs to the same automation |
| inbound_events | Comment or DM, timestamps, optional reply reference, run and processing outcome | Deduplicate by account, kind and source object ID across webhook deliveries |
| runs | Original comment, pinned version, participant, zero-based step, state and deadline | One active run per dialog and one live run per automation within it |
| dead_letters | Failed action, reason, attempt count, timestamps and recovery decision | One open entry per action. Keep closed entries for audit. |
| outbound_actions | Durable send intent, lease, retry count and provider receipt | Unique by run, step and purpose, including one optional correction |

The integration must supply a stable participant key shared by comments and DMs within an account. Assume one private thread per pair. If a platform uses different identifiers, resolve them through the adapter before starting. Never match by display name. For multiple threads per pair, include the thread in routing once known.

Store an optional nonnegative integer cooldownSeconds in each version, defaulting to zero. Reject negative, fractional or nonnumeric values. Use runs.completed_at and a partial index on (account_id, participant, automation_id, completed_at DESC) for completed runs. The latest completion spans versions and posts. Retain the latest timestamp while the rule exists, or preserve it separately before pruning history. The duration on the current rule applies to future admissions, even after edits.

Use runs.queue_slot (1–10) for capacity and queue_seq for FIFO. Slot uniqueness is scoped to account and participant. The partial one_live_rule index prevents concurrent duplicates across versions. Repeated comments refer to the existing run via inbound_events.run_id. The original trigger_id never changes. Clear each slot on exit from queued. Index queued_at for a sweep at 24 hours. The application serializes admission and promotion with the dialog lock.

Dead letters share the transaction that fails a required action. The database enforces one open entry per action. Closing an entry preserves its attempt count and operator decision.

## Publishing a rule

Validate the [definition](../examples/automation.json) in the application. Check the platform, nonempty keyword, supported actions, message limits and positive bounded timeout. Allow an optional public reply first, a sequence of DMs and at most one email wait directly between two DMs. Require a final send. Step positions are stable within a version.

Lock the automation row, insert the next version and update the active pointer in one transaction. Give the application role insert and read privileges on versions only. Match against the active version when processing the comment. Edits affect future matches. Disabling clears active_version. Use the highest published version number independently of the active pointer so an edit while disabled cannot reactivate it. For cancel, persist cancelled_through_version as the highest published version at that point. Re-enabling publishes a higher version, even if the definition is unchanged. This makes outstanding cancellations safe across rapid reactivation. A disconnected account must also block outstanding sends.

Keep step definitions in JSON because the worker reads a whole version at once. Keep operational state relational so constraints and indexes arbitrate concurrent writes. Initially scan enabled rules for one account. If individual accounts accumulate many rules, index normalized keywords at publication.

## Data minimization

Keep pending message bodies encrypted with restricted access. Clear the body when recording its outcome, including ignored messages. Retain the source ID for at least the integration's replay horizon, even after clearing content. After that horizon a replay could be treated as new. Bound retention for unresolved events and alert on backlog before cleanup. Log run IDs and error codes without message bodies, addresses or credentials. A future contact export would need a separate retention and consent decision.
