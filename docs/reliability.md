# Reliability and concurrency

The system can guarantee a single committed intent per logical action in PostgreSQL. What the recipient sees also depends on the provider's delivery guarantees.

## Sending safely

Claim a small batch in a short transaction. Bind a fresh UUID as the lease token and size the lease above the request timeout. Use the same action ID across attempts as the provider idempotency key, scoped by account and environment. The lease token changes on every claim.

```sql
WITH candidates AS (
    SELECT id FROM outbound_actions
    WHERE status = 'ready' AND available_at <= clock_timestamp()
    ORDER BY available_at, id
    LIMIT 20 FOR UPDATE SKIP LOCKED
)
UPDATE outbound_actions AS a
SET status = 'leased', attempts = attempts + 1,
    lease_token = $1, lease_until = clock_timestamp() + interval '60 seconds'
FROM candidates c WHERE a.id = c.id
RETURNING a.*;
```

Commit before calling the adapter. Recheck that the run still expects the step, the account is connected and the lease is current. For a correction, also require a live wait. A correction already in flight can cross a valid response. Cancelling a queued action cannot recall a message.

On completion lock the dialog and then the run, then update the action only if its ID, leased status and token match. Advance only when that update succeeds. A stale worker cannot overwrite a newer result. The token protects database writes but cannot prevent a delayed external call.

## Failure policy

| Situation | Decision |
| --- | --- |
| The same comment arrives under two webhook delivery IDs | Deduplicate on the source comment ID. The original inbox row and run survive. |
| Two valid DMs race | Serialize on the run row. The first transition changes waiting to sending. The second sees the new state and cannot queue another link. |
| A reply races the expiry sweep | Both lock the run and recheck state and database time. At the deadline the wait expires. |
| Worker crashes before committing a transition | The transaction rolls back. The event or action remains recoverable. |
| Rate limit or confirmed temporary rejection | Respect Retry-After, otherwise use capped exponential backoff with jitter. Limit concurrency per account. After five total attempts ending in confirmed rejection, move the required action to the DLQ. Permanent rejection goes there immediately. |
| Public reply succeeds but private messaging is forbidden | Dead-letter the rejected prompt, retaining the public receipt. Never replay the public reply. The requested wording can promise a DM that never arrives. If copy is flexible, use “Check your inbox shortly.” |
| Prompt or link may have been accepted but the response is lost | Follow the ambiguous-send policy below. |
| An optional correction fails | Record the failure and continue waiting. An uncertain correction is never blindly resent. |

### Dead letter queue and manual recovery

For a required send, atomically mark the action and run failed, clear the lease, insert one open dead letter and promote the next queued run. Keep the failed step, stable action key, provider error code, attempt count and timestamps. Emit an operational alert after commit. A DLQ entry never holds a conversation open.

An operator checks the cause, fixes credentials or permissions if needed and chooses retry or discard via the [recovery contract](contracts.md). Lock the dialog, run and entry in that order. Verify the entry is open, the run failed at this step, delivery was definitively rejected and the original action is still allowed. If messaging permission has expired, reject the replay. Discard closes the entry without sending.

For retry, expire stale queue entries and check live rules under the dialog lock. If the same automation is already live or no waiting slot is available in a busy dialog, return 409 and leave the entry open. Otherwise close the entry and resume immediately if idle, or allocate a free slot with fresh queued_at and queue_seq at the tail. Preserve the pinned version, step and all receipts. On promotion rearm the same failed action with a fresh attempt budget and the original action key. Never repeat earlier successful steps. Keep the previous attempt count in the closed entry. Concurrent decisions can close an entry once. Repeated exhaustion opens a new entry. Optional corrections remain best effort.

### Ambiguous sends

A timeout, an uncertain server error or an expired lease may all mean that the provider accepted a message. The database alone cannot distinguish that from a crash immediately before sending.

1. Within the five-attempt budget, if provider idempotency is available and the key is still within its retention window, reschedule the same action with the same key and payload.
2. Otherwise try to reconcile using a provider lookup by client reference. Confirmed acceptance follows the usual success transition. Confirmed absence permits retry within budget. At exhaustion a confirmed absence goes to the DLQ. If the result remains uncertain, stop automatic attempts and proceed to review.
3. If neither is possible, set the action to unknown and the main run to review. Keep its dialog reserved, alert an operator and allow an audited decision to confirm delivery, retry after verified non-delivery, or fail. Preserve buffered replies during prompt review. An optional correction can remain unknown without blocking the run.

This favors avoiding duplicate outreach over automatically completing every run. Manual review has a real cost, so measure it before enabling high-volume campaigns on a new platform.

Review must have an owner and a deadline. Alert operations immediately and escalate after 15 minutes. As a proposed default, after 24 hours close an unresolved run as failed without resending. Keep the action unknown and the evidence available. Lock the dialog and then the run and condition this transition on its current review state. A late receipt can update the audit trail without reopening a closed dialog. If a prompt is confirmed during review, calculate the deadline from original acceptance and expire immediately if overdue.

## Operating signals

Apply a per-account send budget and cap concurrent requests per provider. Select eligible accounts in rotation before claiming small batches within each account. This protects smaller accounts when a popular post floods the queue. Persist retry delays instead of occupying workers. Adding workers helps with processing lag only while provider capacity remains available.

The independent monitor answers whether the journey works. Internal metrics help developers locate the failing stage. Collect counters and histograms from each process on a private metrics endpoint. Use one collector for database-wide gauges so scaling workers does not multiply the backlog.

| Metric | Type | Interpretation |
| --- | --- | --- |
| automation_events_total | Counter by kind and outcome | Track coalesced comments, queue_full outcomes and duplicate traffic |
| automation_runs_total | Counter by terminal state | Track completions, expirations, cancellations and failures |
| automation_queue_depth | Gauge by queue | Count pending inbox events, queued runs and eligible sends separately |
| automation_oldest_age_seconds | Gauge by queue | Measure time since admission or eligibility. Exclude intentional retry delays from ready age |
| automation_send_attempts_total | Counter by result | Separate acceptance, throttling, transient rejection, permanent rejection and unknown delivery |
| automation_step_seconds | Histogram by step type | Track processing latency, excluding time spent waiting for a person |
| automation_dlq_open | Gauge | Count unresolved dead letters |
| automation_review_open | Gauge | Count deliveries awaiting reconciliation |

Use environment and platform as bounded labels. Never label by account, participant, message, email or run ID. Once internal alerting is connected, open a Slack incident for a new dead letter, unknown delivery requiring review or a ready action older than two minutes for five consecutive minutes. Group related alerts and send recovery when the condition clears. A missing scrape means unknown health, never zero backlog. These thresholds are initial assumptions.

## Scaling and monitoring

**First stage.** Run more stateless Express containers when request latency and CPU rise. Scale worker replicas independently when ready-action age rises and provider capacity remains. Use bounded connection pools across replicas. If database locks or I/O dominate, inspect claim queries, batch sizes and indexes before adding workers. If the provider is throttling, reduce concurrency for that account. The same PostgreSQL instance owns the FIFO queue, scheduled retries and DLQ.

Expose only the private /metrics endpoint for internal telemetry initially. External scheduled smoke, regression and E2E checks already have their own Slack notification path in the design. They remain independent of internal telemetry.

**Next stage.** Prometheus can scrape each replica and evaluate alert rules. Grafana can chart queue age alongside provider throttling, failures and DLQ depth. Alertmanager can group related alerts, silence planned maintenance and notify Slack. This stack is optional for the first deployment.

**Service extraction.** Consider separating delivery when provider failures repeatedly starve unrelated work despite separate worker pools, or when provider adapters need independent deployment and isolation. Preserve the existing transactional action record as an outbox and the action ID as the deduplication key. The delivery service reports outcomes to the engine, which remains the sole owner of run transitions. The extra network boundary introduces duplicate and delayed results, so measure the isolation benefit before splitting.

As traffic grows, add overdue wait counts, review age, queue delay percentiles and an SLO for time from comment to accepted prompt. Trace individual runs with opaque correlation IDs in restricted logs. Compare sustained queue delay with throttling before adding workers. If database polling becomes the bottleneck, publish committed actions through an outbox relay while retaining action keys.
