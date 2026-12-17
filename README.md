# Overload-Resilient Marketplace Backend

Multi-tenant marketplace backend that isolates noisy sellers under overload and resumes in-flight workflows after server crashes.

> **Status: phase 1 in progress.** The app starts and connects to PostgreSQL, and Flyway creates the core tables. No API endpoints yet. Everything below describes the plan, and measured results will be added as each phase is finished.

## Problems

Many sellers share one backend. A used-car purchase (reserve, inspect, pay, transfer title) is the example workload.

| # | What goes wrong | Goal |
|---|---|---|
| 1 | One large seller's heavy queries slow down every seller | Other sellers' p99 latency stays close to normal |
| 2 | Long purchases hold request threads until short requests cannot get in | Short requests stay fast while thousands of purchases are in progress |
| 3 | A server crash loses half-finished purchases | Purchases resume from the last completed step, with no duplicate charges |

## Target architecture

```mermaid
flowchart LR
  client[Clients] --> gate
  subgraph app["Application (3 instances)"]
    gate["Admission control<br/>per-seller fair queues"] --> api["Short requests and<br/>purchase entry"]
    engine["Workflow engine<br/>leases, fencing tokens, retries"]
  end
  api --> db[("PostgreSQL<br/>business data and workflow state")]
  engine --> db
  engine --> partner["Partner simulator<br/>inspection, payment, title"]
```

- **Admission control** queues requests per seller, charges heavy queries by the database time they actually use, and adjusts the concurrency limit to database latency.
- **The workflow engine** saves progress in PostgreSQL after every step. Waiting holds no thread, and another instance takes over when a lease expires.
- **Fencing tokens** reject writes from an instance that stalled and lost its lease. **Idempotency keys** let the partner recognize a repeated payment request.

More detail, in Chinese: [requirements](docs/requirements.md) and [design](docs/design.md).

## Roadmap

- [ ] 1. Minimal backend: Spring Boot, PostgreSQL, Flyway
- [ ] 2. Reproduce the three failures and record a baseline: k6, Prometheus, Grafana
- [ ] 3. Workflow engine on a single instance: Testcontainers
- [ ] 4. Crash recovery across instances: Toxiproxy, fault injection
- [ ] 5. Adaptive admission control and fair queuing
- [ ] 6. Deploy to AWS and repeat every measurement

## Requirements

| Tool | Version | Needed from |
|---|---|---|
| Java (JDK) | 21 | Phase 1 |
| Docker with Compose v2 or later | any recent release | Phase 1 |
| k6 | 2.x | Phase 2 |
| AWS CLI and CDK | any recent release | Phase 6 |

PostgreSQL 18, Prometheus, Grafana, and Toxiproxy will run in containers. Gradle comes with the project through its wrapper, and libraries are listed in `build.gradle`.

## Running locally

Start PostgreSQL in Docker:

```bash
docker compose up -d
```

Start the application. Flyway creates the tables on first start:

```bash
./gradlew bootRun
```

Check that the app can reach the database:

```bash
curl localhost:8080/actuator/health
```

It should return `"status":"UP"`. The database password in `compose.yaml` and `application.yaml` is for local development only.

## Known limits

- Concurrency limits are kept per instance, not shared across the cluster.
- Avoiding duplicate charges depends on the partner honoring idempotency keys.
- A single PostgreSQL instance holds both business data and workflow state.
