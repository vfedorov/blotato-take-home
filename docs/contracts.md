# External contracts · v1

The application ships as one Docker image built from TypeScript. Two Node.js entry points run independently. Express serves HTTP and validates untrusted input. The worker polls PostgreSQL and calls the existing social adapter. A separate service owns scheduled verification. Neither runtime starts or imports the other.

## HTTP boundary

All resources below use HTTPS and JSON. IDs are opaque strings, times are UTC RFC 3339. Resolve tenant access from credentials. Never trust a tenant supplied in the body. Return errors as `{"code":"invalid_definition","requestId":"req_7"}` without payloads or credentials.

| Request | Successful response | Access |
| --- | --- | --- |
| GET /v1/health/ready | 200 with status and release, or 503 if the API cannot reach its database | Environment-scoped probe |
| POST /v1/accounts/{accountId}/automations | 201 with automationId and version. Body follows the [definition](../examples/automation.json). | Account editor |
| PUT /v1/accounts/{accountId}/automations/{id} | 200 with new version. Require If-Match with the current quoted version, return 412 on conflict. | Account editor |
| POST /v1/accounts/{accountId}/automations/{id}/disable | Require mode finish or cancel. Return 200 for finish or 202 for asynchronous cancellation. | Account editor |
| POST /v1/accounts/{accountId}/automations/{id}/enable | 200 with a fresh active version of the latest definition. | Account editor |
| POST /v1/events | 202 after durable insert or duplicate detection | Authenticated social integration only |
| GET /v1/accounts/{accountId}/events/{kind}/{objectId} | 200 with processing outcome, run and ordered action summaries | Account reader scoped to that account |

Return 401 for missing credentials, 403 for insufficient scope, 404 for absent objects, 422 for invalid input and 429 with Retry-After for rate limits. The read endpoint can return 404 before ingestion. A readiness check alone cannot establish that workers or the provider are healthy.

### Disable and enable

Send `{"mode":"finish"}` or `{"mode":"cancel"}` when disabling. Missing or unknown mode returns 422. Require an Idempotency-Key for both commands. Replay the original response for the same key and payload. Reusing the key with a different payload returns 409. Serialize commands on the automation row. Both responses confirm that new admissions have stopped. Cancel returns 202 because existing runs may still be closing. Observe individual runs through the event endpoint. Cancelled runs have state `cancelled` and retain prior receipts. Re-enabling never restarts them.

### Internal metrics

GET /metrics on each process's private listener returns 200 with Prometheus text exposition for the [baseline metrics](reliability.md#operating-signals). Restrict access to infrastructure monitoring. The public API and external checker do not require access to this endpoint.

### Normalized event

```json
{
  "accountId": "acct_demo",
  "participant": "actor_9",
  "kind": "comment",
  "objectId": "c17",
  "occurredAt": "2026-01-02T10:00:00Z",
  "body": "pricing",
  "replyToMessageId": null
}
```

The existing adapter verifies platform authenticity, filters edits and outbound echoes and resolves the connected account. For a DM use kind `dm`, the provider message ID as objectId and the referenced provider message ID when available. Preserve that reference with the event until processing completes, including when a reply arrives before the send receipt. Deduplicate by account, kind and objectId. A 202 acknowledges persistence only.

### Observation by source event

```json
{
  "outcome": "started",
  "run": {
    "id": "run_42",
    "state": "waiting",
    "step": 2,
    "actions": [
      {"step": 0, "purpose": "send", "status": "sent", "providerId": "reply_1"},
      {"step": 1, "purpose": "send", "status": "sent", "providerId": "dm_1"}
    ]
  }
}
```

POST and PUT accept optional `cooldownSeconds` at the definition root. Omission or zero disables the limit. Invalid durations return 422. A comment excluded by this rule returns 200 on observation with `{"outcome":"cooldown","run":null}`. The original webhook still receives 202.

A pending event has null outcome. Ignored comments and `queue_full` outcomes have no run. Overflow is a final processing outcome, so webhook delivery still receives 202. A `coalesced` comment points to the existing active or queued run. It creates no action. Both started and queued comments link to a run through its trigger ID. The outcome records admission. Read run.state for the current status. A newly queued run has an empty actions array before promotion. A queued recovery retains the previous action history. Use the same view for an attached DM. Return no raw text or email. Order actions by step and purpose. A sent action means provider acceptance. Only an independent observation at the destination proves receipt.

## Delivery boundary

The worker calls the existing adapter with account, destination (comment ID or participant), content and a stable action key. The adapter returns accepted (provider ID and time), rejected (permanent or retryable with optional retry delay) or unknown. Unknown includes timeouts after dispatch. See [recovery rules](reliability.md).

## Manual recovery

An account-scoped operations role can list open entries with GET /v1/accounts/{accountId}/dead-letters. Return entry ID, run ID, failed step, reason code, attempts and time. Exclude message bodies. POST /v1/accounts/{accountId}/dead-letters/{id}/resolve accepts a decision (retry or discard), an operator reason and an Idempotency-Key header. A retry returns 202 with the existing run ID. Discard returns 200. Repeat requests with the same key and payload return the original result. Conflicting decisions or unsafe replays return 409. Return 409 without closing the entry if all ten waiting slots are occupied or another live run of the same automation exists in that dialog. Reject manual retries while disabled or for versions covered by cancellation, even after reactivation. Discard remains available. Audit the authenticated operator, scope, decision and time. The ordinary external monitor has no recovery permissions.

## Independent verification

The external checks repository owns its Docker image, schedule, fixtures, result store and Slack integration. It consumes v1 over HTTPS with account-scoped credentials. The backend has no test-only production routes. Provide staging fault simulation in a separate adapter simulator. Keep production credentials and test accounts separate. Checks run on a schedule only, with no release gate or rollback.

Additive fields are compatible. Introduce a new major path for breaking changes and verify both versions during migration. The checker stores its own expected contracts so an accidental backend change cannot silently update the test oracle.
