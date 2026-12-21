# Operational extensions

The core automation can run with the API, workers, PostgreSQL and existing social integrations. These additions support operations as traffic grows.

## Scaling and observability

Scale API and worker containers independently. Measure provider throttling, queue age and database contention before splitting services. Begin with a private /metrics endpoint. The [operating plan](reliability.md#scaling-and-monitoring) describes when to separate delivery and add Prometheus, Grafana and Alertmanager.

## Independent scheduled verification

The companion design in **blotato-external-checks** uses its own Docker image, credentials, fixtures, scheduler and result store. It calls [published interfaces](contracts.md) without importing backend code or querying application tables.

| Suite | Staging | Dedicated production accounts |
| --- | --- | --- |
| Smoke | Every 5 minutes, check readiness and an authenticated read | Same read-only checks |
| Regression | Hourly, simulate duplicates, queue limits, expiry and delivery failures | Daily, check fixture history and isolation |
| E2E | Hourly, from comment to link using a simulator | Every six hours, verify the public reply and both DMs from the recipient account |

These intervals are proposals. If the platform prevents inbox observation, record blocked. If observation works but the message misses its deadline, record failed. A provider receipt alone cannot establish delivery. Send developers a Slack incident with the failing step and sanitized evidence, then a recovery notice. A separate watchdog detects missed runs. Checks run on a schedule and have no release gate or rollback permissions.
