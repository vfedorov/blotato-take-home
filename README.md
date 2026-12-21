# Comment-triggered automations

When someone comments **pricing**, reply publicly, ask for their email in a DM, wait for a valid address and send a link. A PostgreSQL row remembers the current step. No worker stays allocated while the customer waits.

This repository contains a backend design, an [example automation](examples/automation.json) and executable PostgreSQL examples. The HTTP service, workers and scheduled checks are specified here as designs.

## Assumptions

The existing social integration authenticates events, identifies the same participant across comments and DMs, and provides reply and send operations. Match the entire comment on any post of the connected account after trimming and case folding. Ignore edits and outbound echoes. The example checks email syntax, clears the processed message and keeps no contact record. Syntax alone cannot establish ownership.

## System architecture

One TypeScript codebase ships as a Docker image. Run the Express API and Node.js workers separately. The API acknowledges events after durable insertion. Workers poll for work, evaluate rules and send messages through the existing adapter.

```mermaid
flowchart LR
    Social[Existing social integrations] -->|Comments and DMs| Ingress[Event handler]
    Ingress -->|Persist before acknowledgement| DB[(PostgreSQL)]
    DB -->|Pending events and due waits| Engine[Automation worker]
    Engine -->|Commit state and next action| DB
    DB -->|Claim ready actions| Sender[Delivery worker]
    Sender -->|Reply or DM| Social
    Sender -->|Record result and advance| DB
```

## Data model

| PostgreSQL records | What they preserve |
| --- | --- |
| automations and automation_versions | Account, trigger priority and immutable steps. Each run pins one version. |
| inbound_events | Source object ID, participant, reply reference and outcome. Duplicate webhooks reuse the same row. |
| runs | Original trigger, current step, state, deadline and queue position. Several comments can refer to one run. |
| outbound_actions and dead_letters | One send intent per run, step and purpose, its delivery receipt and any failure requiring manual recovery. |

See the [ER diagram and constraints](docs/data-model.md) and [HTTP contracts](docs/contracts.md).

## Execution model

| Step | Action | Next transition |
| --- | --- | --- |
| 0 | Reply “Sent you a DM!” | On acceptance, queue the private prompt. |
| 1 | Ask for an email by DM | Record the provider receipt and open a 24-hour wait. |
| 2 | Process a reply to the prompt or its correction | Ask once for a correction on invalid input. A valid address queues the link. |
| 3 | Send the configured link | Mark the run complete and release the dialog. |

A plain DM may not identify a campaign. Allow one active run per connected account and participant. If one comment matches multiple rules, choose the highest priority and then the lowest rule ID.

- **Same automation.** Attach repeat comments to the active or queued run without a second public reply, prompt or deadline extension. After success, the example applies a customer-configurable one-hour cooldown.
- **Different automation.** Queue up to ten waiting runs per dialog in FIFO order. Expire each after 24 hours in the queue. Record overflow as `queue_full` without displacing earlier work. The separate email deadline begins only after the prompt is accepted.

The [state machine and sequence diagram](docs/execution-model.md) cover early replies, handoff, expiry and cancellation.

## Reliability and concurrency

Commit each transition and the next outbound action together. Call the provider outside the transaction. If a worker crashes before commit, the inbox event remains pending. If two valid replies race, only one can change the run from waiting to sending. A reply received before the prompt receipt stays buffered.

A timeout after dispatch can mean the provider already accepted the message. Reuse a supported idempotency key or reconcile the receipt. If delivery remains uncertain, pause for review. Confirmed failures after bounded retries go to a dead letter queue for [manual recovery](docs/reliability.md). The database can enforce one intent, but external delivery depends on the provider.

## Engineering trade-offs

Linear, versioned steps let customers change the sequence without deploying code. Arbitrary branching would complicate validation and recovery. PostgreSQL keeps scheduling and state atomic at the cost of polling and contention. Serializing each dialog can delay another campaign, but avoids sending two links in response to one address.

## Optional extensions

[Operational extensions](docs/optional-extensions.md) cover scaling, metrics and a separate scheduled verification service with Slack alerts. Production E2E success requires the test recipient to observe both DMs.

## Database examples

Run from the repository root against an empty disposable PostgreSQL database.

```sh
psql -X -d blotato_test -f examples/check.sql
```

[The checks](examples/check.sql) load the [schema](examples/schema.sql) in a transaction and roll back. They exercise constraints, queue expiry and email resumption. The application still owns rule selection, queue admission, delivery and operator workflows.

## AI usage disclosure

I chose the state machine, technology stack, queue policies, recovery strategy and independent monitoring approach. I used OpenAI Codex to compare alternatives, draft the design and SQL, review edge cases and run database checks.
