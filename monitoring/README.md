# Fraud platform monitoring

Load `monitoring/alert-rules.yml` through Prometheus `rule_files` and send firing alerts to the platform Alertmanager. Import or provision the two JSON files in `monitoring/dashboards/` in Grafana. Select the Prometheus data source for the environment in each dashboard. **Fraud platform health** shows HTTP traffic, relay backlogs and broker failures. **Fraud decisions and model inference** shows persisted decisions, labelled simulator runs and model behavior.

## Scrape targets

Scrape each pod separately. Set the target's `job` label to the service name below and preserve its `instance` label. For Kubernetes, attach the pod namespace as `namespace`. The dashboards and rules group replicas within that namespace. Use one cluster per selected Prometheus data source.

| Target `job` | Port | Metrics path |
| --- | ---: | --- |
| `api-gateway` | 9090 (management) | `/actuator/prometheus` |
| `transaction-service` | 8081 | `/actuator/prometheus` |
| `risk-management-service` | 8082 | `/actuator/prometheus` |
| `customer-service` | 8083 | `/actuator/prometheus` |
| `auth-service` | 8084 | `/actuator/prometheus` |
| `audit-service` | 8085 | `/actuator/prometheus` |
| `notification-service` | 8086 | `/actuator/prometheus` |
| `ml-service` | 9100 (metrics container) | `/metrics` |
| `simulator-control` | 8087 | `/metrics` |
| `rabbitmq` | 15692 | `/metrics/per-object` (`rabbitmq_prometheus` plugin) |

The application endpoints expose their own metrics. Prometheus supplies `up{job,instance}`. Per-queue metrics from RabbitMQ supply the `vhost` and `queue` labels used for dead letters. The frontend image serves HTTP on 8088. Use an HTTP probe on `/` for static-console availability. The gateway traffic panels measure API calls.

## Series used by the dashboards and alerts

| Signal | Prometheus series and relevant labels |
| --- | --- |
| Java HTTP traffic, 5xx ratio and mean latency | `http_server_requests_seconds_count`, `http_server_requests_seconds_sum` (including `status`, `method`, `uri`). Exclude `/actuator` traffic. |
| Java HTTP latency percentiles | `http_server_requests_seconds_bucket{le}`, with fixed buckets from 50 ms to 12 s, set by `MANAGEMENT_METRICS_DISTRIBUTION_SLO_HTTP_SERVER_REQUESTS` in `k8s/apps/`. The share of requests over 2 s is exact (`le="2.0"`). A p95 is an estimate between two buckets, and cannot exceed 12 s. |
| Persisted decisions and open human reviews | `risk_decisions_stored{decision}` (`APPROVE`, `BLOCK`, `REVIEW`), `risk_reviews_open`. Replicas read the same database, so use `max` across replicas. |
| Risk-to-ML fallbacks and circuit breaker | `risk_ml_fallbacks_total{cause}` (`unavailable`, `circuit_rejected`), `risk_ml_circuit_state{state}` (1 for the current state on each replica). |
| Model calls, inference latency and uncertainty | `ml_predictions_total{outcome}` (`success`, `error`, `unavailable`, `invalid_features`), `ml_inference_seconds_bucket{le}`, `ml_uncertainty_bucket{le}`. Uncertainty is observed on successful predictions. |
| Automatic simulator runs | `sim_requests_total{status}`, `sim_decisions_total{decision,reason,truth}`, `sim_latency_seconds_bucket{le}`. The labelled decisions come from automatic runs with known ground truth. |
| Manual simulator submissions | `sim_manual_total{decision,reason,status}`. Interactive cases have their own panel. |
| Outbox relays (auth, customer, risk) | `outbox_pending_events` from each producer database, `outbox_publish_failures_total` from each relay process. Take the maximum backlog per service and sum the rates of failed publication attempts. |
| RabbitMQ dead letters | `rabbitmq_queue_messages_ready{vhost,queue}` for vhost `fraud` and queues ending in `.dlq`. |

Run some simulated traffic to populate the outcome counters and latency histograms. An idle interval produces no latency percentile. The team demo's synthetic labels exercise the dashboard; model performance estimates require the ML team's held-out data.

## Where alerts go

Alertmanager posts firing alerts to `notification-service` (`POST /internal/alerts`), which shows them in the console.
There is no second channel, by decision (2027-01-02): no e-mail is sent.

**Limit:** the console cannot show an alert about its own path. If `notification-service`, PostgreSQL, `api-gateway` or
`frontend` is down, nobody is told. The alert stays visible in Alertmanager and Grafana, which must be opened by hand.

The network path is open only for the pods labelled `app.kubernetes.io/name: prometheus` or `alertmanager` in the
namespace `monitoring` (`k8s/network/networkpolicies.yaml`, checked by `make k8s-netpol-test`).

## Initial alert thresholds

| Alert | Condition |
| --- | --- |
| `FraudServiceUnreachable` | All discovered targets for an application job in a namespace are down for 2 minutes, or the gateway job is entirely absent for 2 minutes. |
| `FraudGatewayHigh5xxRate` | Over 5% HTTP 5xx for 5 minutes, with at least 20 application requests in the rolling 5-minute window. |
| `FraudMlCircuitOpen` | At least one risk replica reports an open or forced-open circuit for 2 minutes. |
| `FraudOutboxBacklog` | A producer has over 100 pending events for 10 minutes. |
| `FraudOutboxPublishFailures` | At least 3 failed publish attempts in a rolling 5-minute window for 2 minutes. |
| `FraudDeadLettersWaiting` | A dead-letter queue has a ready message for 2 minutes. |

These operating thresholds are proposed for the first deployment. Review them against the k6 baseline and the expected traffic. Check the rule file with `promtool check rules monitoring/alert-rules.yml`.
