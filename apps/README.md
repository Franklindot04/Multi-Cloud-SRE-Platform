# Applications

A small order-processing system that gives the platform realistic workloads to operate, measure and break. It is sample code: the payments service is a simulation and no real payment data or money is involved. Design rationale is in [ADR-0013](../docs/adr/0013-sample-application-design.md); the API contracts are in [`docs/api`](../docs/api).

| Service | Language | Port | Role |
| --- | --- | --- | --- |
| [`gateway`](gateway) | Go | 8080 | Public entry point; proxies `/api/orders` and `/api/payments/{id}` |
| [`orders`](orders) | Python (FastAPI) | 8081 | Order lifecycle; calls payments, then the notifier |
| [`payments`](payments) | Java (Spring Boot) | 8082 | **Simulated** payment authorization with strict idempotency |
| [`notifier`](notifier) | Go | 8083 | Records the notifications that would be sent; delivers nothing |

Also built here, but not one of the sample services: [`remediation`](remediation) (Go, a platform component in the `observability` namespace), which records read-only snapshots of the cluster for the assist alerts; see [ADR-0030](../docs/adr/0030-automated-remediation.md). It shares the build, test and image path (`scripts/apps.sh`, the `apps` and `images` workflows) and is deployed by its own chart in `platform/observability/remediation`.

By default storage is in memory behind a repository interface in every service, and data is lost on restart. The services can instead use the data layer (PostgreSQL, a Valkey cache and RabbitMQ, defined in [`platform/data`](../platform/data)), selected by environment variables: `STORAGE=memory|postgres` (orders, payments), `CACHE=none|valkey` (orders) and `MESSAGING=http|rabbitmq` (orders, notifier). The defaults are `memory`, `none` and `http`, so nothing changes unless you ask for it. Orders publishes events through a transactional outbox; see [ADR-0015](../docs/adr/0015-service-data-integration.md). Run the whole thing with `make integration-test` or see [local development](../docs/runbooks/local-development.md).

## Pinned versions

Checked on **2026-10-26**; the Go, Python, Spring Boot and Maven patch releases and the base images were brought up to date on **2026-12-20**.

| Component | Version | Where checked |
| --- | --- | --- |
| Go | 1.27.5 | go.dev download list (latest stable on 2026-12-20; fixes the net/http and other standard library vulnerabilities of 1.27.3, for example CVE-2026-97044; 1.26.12 is the previous release line) |
| Python | 3.14.11 | The Docker Hub `python` tags (the newest 3.14 patch on 2026-12-20). The 3.15 line exists (3.15.1 released 2026-10-09); 3.14 stays the line the dependencies are locked and tested with |
| Java | 25 (LTS) | The current Long-Term Support release; JDK image `maven:3.9.16-eclipse-temurin-25-noble` |
| FastAPI | 0.162.0 | PyPI |
| Uvicorn | 0.54.0 | PyPI |
| HTTPX | 0.28.1 | PyPI |
| Pydantic | 2.14.1 | PyPI (pulled in by FastAPI, pinned by the lock file) |
| prometheus-client (Python) | 0.26.0 | PyPI |
| Spring Boot | 4.1.4 | Maven Central, endoflife.date (4.1 released 2026-06-30; 3.5 is already past its end of life). 4.1.4 is the newest 4.1 patch on 2026-12-20 |
| Prometheus Java client (`prometheus-metrics-*`) | 1.10.0 | Maven Central. Overrides the 1.7.0 managed by Spring Boot, set with `prometheus-client.version` in the POM |
| Prometheus Go client (`client_golang`) | v1.25.0 | Go module proxy |
| `golang.org/x/net` (gateway, notifier; indirect, through gRPC) | v0.64.0 | Go module proxy. The first release that fixes CVE-2026-78661, CVE-2026-97044 and CVE-2026-97047 of v0.60.0; it brings `golang.org/x/sys` v0.50.0 and `golang.org/x/text` v0.44.0 |
| Maven (wrapper) | 3.9.16 | Maven Central (newest 3.9 patch on 2026-12-20) |
| Checkstyle (plugin / engine) | 3.6.0 / 14.3.0 | Maven Central |
| Test and lint tools | pytest 9.1.1, pytest-asyncio 1.4.1, ruff 0.17.2 | PyPI |

### Data layer libraries

Checked on **2026-10-27**. Each choice is justified in [ADR-0015](../docs/adr/0015-service-data-integration.md); all are maintained and permissively licensed (psycopg was rejected as LGPL-3.0).

| Service | Component | Version | Licence | Where checked |
| --- | --- | --- | --- | --- |
| orders | asyncpg (PostgreSQL driver and pool) | 0.32.0 | Apache-2.0 | PyPI |
| orders | valkey-py (Valkey client) | 6.2.0 | MIT | PyPI |
| orders | aio-pika (AMQP client) | 10.2.1 | Apache-2.0 | PyPI (pulls in aiormq 7.2.4 and pamqp 4.0.1) |
| notifier | amqp091-go (AMQP client) | v1.16.0 | BSD-2-Clause | Go module proxy |
| payments | Flyway (`flyway-core`, `flyway-database-postgresql`) | 12.4.0 | Apache-2.0 | Managed by Spring Boot 4.1.4 (the newer 13.x line is not in its dependency management) |
| payments | HikariCP | 7.0.2 | Apache-2.0 | Managed by Spring Boot 4.1.4 |
| payments | PostgreSQL JDBC driver | 42.7.15 | BSD-2-Clause | Managed by Spring Boot 4.1.4 |

Local data images (unchanged from the data layer change): `postgres:18.6-alpine`, `valkey/valkey:9.1.2`, `rabbitmq:4.4.0-management`.

Python dependencies are locked with hashes in `orders/requirements.txt` (and `requirements-dev.txt`); `pip install --require-hashes` rejects anything else. Regenerate with `uv pip compile --python-version 3.14 --generate-hashes --no-header requirements.in -o requirements.txt` (details in the [orders README](orders/README.md#dependencies)). Go dependencies are locked by `go.sum`. Java uses the Spring Boot dependency management plus the Maven wrapper (`mvnw`, `.mvn/wrapper`).

### Container base images

| Stage | Image |
| --- | --- |
| Go build | `golang:1.27.5-alpine3.24` (there is no 1.27.5 tag on Alpine 3.23; the build stage moved to 3.24, the runtime is distroless) |
| Go runtime (gateway, notifier, remediation) | `gcr.io/distroless/static-debian13:nonroot` |
| Python build and runtime (orders) | `python:3.14.11-slim-trixie` |
| Java build | `maven:3.9.16-eclipse-temurin-25-noble` |
| Java runtime (payments) | `gcr.io/distroless/java25-debian13:nonroot` |

Images are pinned to specific version tags. The official images rebuild only the newest patch tag of a line with the operating system's security updates, so an older patch tag (for example `python:3.14.9-slim-trixie`) falls behind and its scan fails; the fix is the newest patch tag of the same line, not an ignore entry. CI builds `linux/amd64` images and publishes them to `ghcr.io/<owner>/<service>`. The distroless `nonroot` tags move with security updates, so they are the least strict pin. **Digest pinning** of the base images (`image@sha256:...`) is still open: it needs a job that resolves each tag to a digest, writes it into the Dockerfiles and proposes updates. The published images are scanned, signed and have an SBOM and provenance ([ADR-0019](../docs/adr/0019-image-supply-chain.md)).

## Conventions shared by every service

- **Contract:** [`docs/api`](../docs/api) holds one OpenAPI file per service. Errors always use `{"error": {"code", "message", "request_id"}}`.
- **Endpoints:** `/healthz` (alive, process only), `/readyz` (ready; the gateway checks orders and payments; orders requires payments and, with PostgreSQL, the database, and reports the notifier, Valkey and RabbitMQ as degraded when they are down; payments requires its database; the notifier requires RabbitMQ when it consumes from it), `/metrics` (Prometheus).
- **Metrics:** `http_requests_total{service,method,route,status}`, `http_request_duration_seconds{service,method,route}` (buckets 0.005 to 10 seconds) and `http_requests_in_flight{service}`. The `route` label is the route template (for example `/orders/{order_id}`), never the raw path, and unmatched requests share the value `unmatched`.
- **Logs:** one JSON object per line on stdout with `timestamp`, `level`, `message`, `service`, `request_id`, `trace_id`, `method`, `route`, `status` and `duration_ms`. A request ID is generated when `X-Request-Id` is missing or invalid. `X-Request-Id` and the W3C `traceparent` header (same trace, new span) are sent on every outbound call. In every service `trace_id` is the trace ID of the active span when tracing is on (see [Tracing](#tracing-gateway-orders-payments-and-notifier)); without a span it is the ID from the `traceparent` header.
- **Resilience:** explicit timeouts on every outbound call, bounded request bodies (default 1 MiB), graceful shutdown on SIGTERM (fail `/readyz`, wait the drain period, then stop accepting and finish in-flight requests).
- **Configuration:** environment variables only, validated at startup with every problem reported together; a bad configuration exits with status 2. No config files. Secrets are read from `<NAME>` or `<NAME>_FILE` (a mounted secret), never from the repository, and are never logged.
- **Data layer series** (same names in every service that has the component): `db_pool_connections{state}`, `db_query_duration_seconds{operation}`, `cache_requests_total{result}`, `outbox_unpublished_events`, `outbox_oldest_unpublished_age_seconds`, `messages_published_total{result}`, `messages_consumed_total{result}` and `dead_letter_messages_total`. Label values are small fixed sets; the service READMEs list them. The request ID and `traceparent` appear in database-layer log lines and travel as message headers.
- **Fault injection** (off by default): `FAULT_INJECTION_ENABLED`, `FAULT_LATENCY_MS`, `FAULT_ERROR_RATE`. It never touches `/healthz`, `/readyz`, `/metrics` or `/version`, and a startup log line says when it is on.
- **Containers:** multi-stage builds, non-root numeric user, read-only root filesystem compatible (payments needs a writable `/tmp`), no `HEALTHCHECK` (Kubernetes uses the probes).

## Tracing (gateway, orders, payments and notifier)

All four services send traces to the OpenTelemetry Collector over OTLP/gRPC: the Go services and the Python orders service as described below, and the Java payments service with the OpenTelemetry Java SDK (see its [README](payments/README.md#tracing)). Together they give one trace from the gateway through orders and payments to the notifier. **Tracing is off unless an endpoint is set**, so local runs, tests and CI need no Collector. The SDK reads the standard `OTEL_*` variables and nothing else is needed:

| Variable | Default | Description |
| --- | --- | --- |
| `OTEL_EXPORTER_OTLP_ENDPOINT` | unset (off) | Collector address, for example `http://otel-collector.observability.svc.cluster.local:4317`. `OTEL_EXPORTER_OTLP_TRACES_ENDPOINT` also turns it on |
| `OTEL_SERVICE_NAME` | the service name | Value of `service.name` |
| `OTEL_RESOURCE_ATTRIBUTES` | unset | Extra resource attributes, for example `service.namespace=shop` |
| `OTEL_TRACES_SAMPLER`, `OTEL_TRACES_SAMPLER_ARG` | parent-based, everything | For example `parentbased_traceidratio` with `0.1` to sample one trace in ten; a trace the caller sampled is always kept |
| `OTEL_SDK_DISABLED`, `OTEL_TRACES_EXPORTER` | unset | `true` or `none` turn tracing off even when an endpoint is set |
| `OTEL_EXPORTER_OTLP_INSECURE`, `OTEL_EXPORTER_OTLP_HEADERS`, `OTEL_BSP_*` and the other exporter and batch settings | SDK defaults | Read by the SDK |

The connection is plain (no TLS) when the endpoint starts with `http://`, which is meant for a Collector inside the cluster, and uses TLS when it starts with `https://`. `deploy/helm/values/gateway.yaml`, `orders.yaml`, `payments.yaml` and `notifier.yaml` set these variables for the cluster. Resource attributes are `service.name`, `service.version` (from `APP_VERSION`; orders uses 1.0.0 when it is not set, and payments has no version when it is not set) and, from `OTEL_RESOURCE_ATTRIBUTES`, `service.namespace`.

Spans are batched and exported in the background. A Collector that is missing or slow costs the spans and one warning line a minute in the service log; it never fails a request and it does not delay startup. On shutdown the services wait up to 5 seconds for the queued spans.

| Service | Span name | Kind | Notes |
| --- | --- | --- | --- |
| gateway, orders, payments, notifier | `GET /api/orders/{id}` in the gateway, `GET /orders/{order_id}` in orders, `POST /payments/authorize` in payments (method and route template) | server | One for every request except `/healthz`, `/readyz`, `/metrics` and (in orders and payments) `/version`. Continues the trace of an incoming `traceparent`. Attributes are the standard HTTP ones plus `http.route`; a 5xx response or a recovered panic sets the status to error. A request that matches no route is named `GET unmatched` in the Go services. Orders uses the FastAPI instrumentation for this span; an unhandled exception sets the status to error and records only the exception type |
| orders | `db create_order`, `db get_order`, `db list_orders`, `db transition_order`, `db mark_payment_unavailable` | client | One for each repository operation of a request, with `db.system.name` and `db.operation.name` (the operation name above). No SQL text and no parameters; see the privacy note. The outbox poll and the Valkey calls have no spans |
| payments | `payments.decide` | internal | The authorization decision, only for an idempotency key that is new (a replay makes none). The one attribute is `payments.decision` (`approved` or `declined`), plus `payments.decline_reason` (a fixed code such as `amount_exceeds_limit`) when declined. No order, amount, currency or customer data |
| payments | `db save_payment`, `db get_payment` | client | One for each repository operation when PostgreSQL is used, with `db.system.name` and `db.operation.name`. No SQL text and no parameters. The in-memory repository has none |
| orders | `POST payments:8082` (method and host from the configured URL) | client | One for each payment authorization. Attributes: `http.request.method`, `url.scheme`, `server.address`, `server.port`, `http.response.status_code`. The `traceparent` sent to payments names this span. A 5xx answer or a connection error or timeout sets the status to error, with the exception type as the only detail. Written by hand, so it carries no URL, query, headers or bodies; the readiness probe and the notifier call have no span |
| orders | `platform.events publish` | producer | One for each event sent to RabbitMQ by the outbox relay. A child of the span that was active when the order changed (kept in the outbox row as a `traceparent`); its own context is written into the message headers as a `traceparent` string, so the notifier's consumer span joins the trace of the request. Attributes: `messaging.system`, `messaging.operation.type`, `messaging.destination.name`, `messaging.rabbitmq.destination.routing_key`, `messaging.message.body.size` |
| gateway | `GET orders:8081` (method and host) | client | One for each call to orders or payments, with the standard HTTP client attributes; its context goes out in `traceparent` |
| notifier | `notifier.orders process` | consumer | One for each RabbitMQ message. A child of the trace context in the message headers (`traceparent`, `tracestate`), or a new trace when there is none. Attributes: `messaging.system`, `messaging.operation.type`, `messaging.destination.name`, `messaging.rabbitmq.destination.routing_key`, `messaging.message.body.size` |
| notifier | `record notification` | internal | Child of the consumer span, around storing the notification; attribute `notifier.event_type` |
| notifier | `notifier.orders.retry publish` or `platform.events.dlx publish` | producer | When a message is sent to the retry queue or the dead-letter queue. The new trace context is written into the message headers |

A failed span has the status error and the error recorded as an event, with a short reason as the description.

**Privacy.** The HTTP server and client spans carry the standard URL and client attributes, so order ids in paths, any query string and the client address end up in span attributes; keep personal data out of URLs. Message bodies and message headers are never recorded as attributes. The payments call span of orders has no URL, headers or bodies. The server span of payments is also written by hand in the service's own filter and records only the method, the scheme, the route template and the status code: no path, query, client address or headers. The database spans of orders and payments have no SQL text and no parameters, because the database instrumentation that exists for asyncpg always records the statement text (only the parameters can be switched off), with no option to leave it out; the spans are written by hand and carry only the fixed operation name, and a failed one records the exception type, not its message. Tempo keeps traces for 24 hours on an `emptyDir`, so they are also lost when its pod restarts.

Log lines written while the notifier handles a message carry the same `trace_id` field as the request lines: the consumer span's trace ID, or the one in the message's `traceparent` header when tracing is off, and no field when neither exists. In orders every log line written inside a span carries `trace_id` (the request line always did), including the lines written while an event is published.

## Working with the code

```bash
make apps-test       # unit and handler tests (skips a service whose toolchain is missing)
make apps-lint       # go vet and gofmt, ruff, checkstyle
make apps-build      # container images sre-sample/<service>:local
docker compose -f apps/docker-compose.yml up --build -d
make smoke-test-stack  # start the stack, run the end-to-end checks, always stop it (logs on failure)
make smoke-test        # the same checks against a stack that is already running (client only)

cp apps/.env.example apps/.env   # local throwaway credentials, not tracked
make integration-test            # stack on PostgreSQL, Valkey and RabbitMQ: integration, smoke and chaos tests, always torn down
make smoke-test-integration      # only the smoke test with --integration
```

See the [local development runbook](../docs/runbooks/local-development.md). CI (`apps` and `images` workflows) and image publishing are described in [ADR-0017](../docs/adr/0017-ci-pipeline-and-image-publishing.md) and the [releasing images runbook](../docs/runbooks/releasing-images.md); `make scripts-test` tests the helper scripts and `APPS_SERVICES=orders make apps-test` runs one service. Deployment to Kubernetes is described in the [service deployment runbook](../docs/runbooks/service-deployment.md); the chart is in [`deploy/helm`](../deploy/helm).

## Not in this change

Digest-pinned base images; network policies, autoscaling and progressive delivery; backups of the data layer; authentication.
