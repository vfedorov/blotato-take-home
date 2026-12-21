# Execution model

A run points to the step currently being executed. Only the delivery result advances a send step. Waiting uses a row and a deadline, so deployments and worker restarts do not interrupt a conversation.

## Run transitions

```mermaid
stateDiagram-v2
    [*] --> sending: idle dialog
    [*] --> queued: busy dialog
    queued --> sending: dialog available
    queued --> expired: 24 hours in queue
    sending --> sending: queue next send
    sending --> waiting: prompt accepted
    waiting --> waiting: invalid reply
    waiting --> sending: valid email
    waiting --> expired: deadline
    sending --> completed: final send accepted
    sending --> failed: permanent rejection or retries exhausted
    sending --> review: unresolved delivery
    review --> sending: retry approved or next send
    review --> waiting: prompt confirmed
    review --> expired: prompt already overdue
    review --> completed: final send confirmed
    review --> failed: abandoned or unresolved
    queued --> cancelled
    sending --> cancelled
    waiting --> cancelled
    review --> cancelled
    cancelled --> [*]
    expired --> [*]
    completed --> [*]
    failed --> queued: retry while busy
    failed --> sending: retry while idle
    failed --> [*]: closed
```

## Example conversation

```mermaid
sequenceDiagram
    participant I as Social integration
    participant H as Event handler
    participant D as PostgreSQL
    participant W as Workers
    I->>H: Comment c17 from Alex on account A
    H->>D: Insert inbox event and commit
    H-->>I: Acknowledge
    W->>D: Match pricing, create run and queue step 0
    W->>I: Reply to c17 with Sent you a DM!
    I-->>W: Accepted
    W->>D: Mark sent and queue step 1
    W->>I: Ask Alex for an email
    I-->>W: Accepted at T
    W->>D: Set waiting at step 2 until T + 24 hours
    Note over W,D: No worker is reserved
    I->>H: DM from Alex on account A
    H->>D: Attach event to this run and commit
    H-->>I: Acknowledge
    W->>D: Validate, advance and queue step 3 atomically
    W->>I: Send pricing link
    I-->>W: Accepted
    W->>D: Mark sent and complete run
```

## Ingress and matching

On insert, use the stable comment or message ID as the deduplication key. Acknowledge a duplicate without changing the original row. If PostgreSQL is unavailable, return a retryable failure to the integration.

For a DM, bind it to the active run at ingestion. If there is none, record it as unrelated. Never move a saved DM to a later run. A prompt can only be sent after its run commits, so a genuine fast reply already has a run to bind to.

For each pending comment, run the following in a short transaction.

```text
lock pending comment, skipping rows another worker owns
select first matching active version by priority DESC, automation ID ASC
if no match or self-authored:
    finish event as ignored
else:
    take a transaction-scoped lock for account and participant
    recheck the selected version under a shared automation row lock
    if it changed or was disabled, restart matching before inserting a run
    apply cancellation cutoffs, expire stale queue entries and promote if idle
    find a live run for the same automation, regardless of version
    if found:
        link this event to that run and finish as coalesced
    else if inside cooldown:
        finish as cooldown
    else if dialog idle:
        create a run, schedule step 0 and finish as started
    else if ten queue slots occupied:
        finish as queue_full
    else:
        pin version, allocate a free slot, sequence and timestamp
        create a queued run and finish as queued
commit
```

Finishing an event records its outcome and clears its body. FIFO is the order in which runs enter the queue under the dialog lock, using a monotonically increasing queue sequence assigned on admission. The active-dialog index remains the last line of defense. A queued run has no eligible outbound action or running email timer. A recovery keeps the failed action and prior receipts. Only the selected rule for each distinct comment enters the queue.

### Repeat comments

Deduplicate source object IDs first. A distinct comment for the same automation joins its queued, sending, waiting or review run via inbound_events.run_id. Keep the original trigger and pinned version. No extra public reply, queue slot, timer reset or position change occurs. Check this even when the queue is full. A completed, failed, cancelled or expired run cannot collect new comments. Replaying a webhook never starts a fresh cooldown. For a distinct comment without a live run, apply the selected rule's current cooldown at admission under the dialog lock. A blocked match ends processing without trying lower-priority campaigns. With no prior completion the comment qualifies.

Record completion time using the database clock when the final send is confirmed, in the same transaction as the completed transition. The service can observe provider acceptance even when recipient inbox access is unavailable. Failed and expired runs do not reset the clock. At the exact cutoff a new comment qualifies. A suppressed comment is never replayed automatically.

The worker evaluates eligibility at processing time. A delayed webhook can therefore qualify after a cooldown has ended.

## Queue capacity and expiry

Each dialog has ten waiting slots in addition to the active run. Reject overflow without sending, evicting or rescheduling. Under the dialog lock, call expire_queue before admission and promotion. A periodic sweep also expires unattended rows. A run becomes ineligible at queued_at + 24 hours. Clear its slot, retain its history and send nothing. The email wait has a separate clock. Slot numbers are reusable and never determine FIFO order.

## Handoff

Acquire the same dialog lock before the run lock on every path that can end a run. In the transaction that completes, expires or fails the active run, promote the oldest eligible queued run to sending, clear its slot and insert its first action. For an authorized DLQ retry, rearm the existing failed action at its saved step instead. Use this same promotion rule on admission and manual recovery so a new arrival cannot jump the queue. Review holds the slot until resolved or timed out. A queued run never receives a buffered DM from its predecessor.

For example, if a future demo rule matches while pricing is waiting, demo stays queued. The pricing reply advances pricing only. Once pricing ends, demo can send its own prompt. This example does not require adding a second campaign to the initial product.

## Disabling an automation

| Customer choice | New matches | Existing runs |
| --- | --- | --- |
| finish | Stop admitting | Keep queued and active runs on their pinned versions, including scheduled retries and existing deadlines |
| cancel | Stop admitting | Cancel queued, sending, waiting and review runs. Do not retry or restart them |

The disable transaction locks only the automation row and clears the active pointer. Cancel also records a durable version cutoff. A worker scans affected runs in small batches, locking the dialog before the run. Cancel unsent actions, stop timers and promote the next eligible run if the active slot was released. Skip cancelled versions during promotion. Unrelated campaigns keep their FIFO positions. Cancellation never starts a cooldown.

Recheck the cutoff before dispatch, on reply processing, during recovery and before advancing a run. A send already authorized when cancellation commits can still arrive. Record any late receipt or uncertain result for audit without advancing the cancelled run or retrying it. Re-enabling creates a fresh version above the cutoff. Existing completed runs and their cooldowns remain intact.

## Delivery and reply handling

After a successful send, lock the dialog and then the run and verify the action's lease token. Mark the action sent and inspect the next step from the pinned version in the same transaction. Queue the next send, enter waiting, or complete if no step remains. Sending a correction leaves the step unchanged.

A user can reply while the prompt's API response is still in flight. Keep that DM pending while the run is sending the prompt. The inbox worker selects attached DMs again once the run is waiting. It also clears irrelevant DMs on terminal runs or after the wait has advanced. Avoid polling buffered rows in a tight loop by filtering candidates by run state.

```text
begin
lock dialog, then run, then a pending DM belonging to it
if prompt receipt pending or referenced correction receipt still in flight:
    defer
else if outside the wait or reply matches neither prompt nor correction:
    finish as unrelated
else if database clock >= deadline:
    expire run and finish as late
else if trimmed body is not a single syntactically valid email:
    enqueue correction for this wait ON CONFLICT DO NOTHING
    finish as invalid
else:
    call accept_email(run_id, event_id)
    if advanced:
        cancel any ready correction and finish as accepted
    else:
        recheck state and record why the reply was skipped
commit
```

Use a standard email parser with a length limit. Only the backend calls [accept_email](../examples/schema.sql) after validation. The function checks the bound event and conditionally updates the run, inserting the next action from the updated row. A failed insert rolls back the transition. No address is needed to render the link.

For an explicit reply, accept either the prompt's provider ID or the correction's provider ID for this run and wait. If the matching receipt could still be in flight, defer until it is resolved or the wait expires. Never fall back to timestamps for a mismatched reference. For unthreaded messages require a comparable provider clock and a timestamp strictly after the prompt. A later unthreaded message could still refer to an older conversation.

The handler validates syntax and checks clock comparability before calling accept_email. The SQL verifies recorded references or the strict time guard, then advances and queues the link atomically.

## Expiry

An indexed sweep finds due waits in small batches. For each candidate, try the dialog lock before locking the run. Skip busy dialogs, recheck state and deadline, then expire the wait and promote its successor. Cancel ready corrections in the same transaction. The cutoff is processing time, so even a DM sent just before expiry can lose during a backlog. This keeps closed runs closed. Monitor inbox lag and revisit the rule if the product needs an arrival-time guarantee.
