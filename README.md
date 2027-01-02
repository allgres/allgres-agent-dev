# Allgres

## Postgres Is All You Need.

**Your agents, their tools, their decisions, and the audit trail—in PostgreSQL.**

Allgres makes PostgreSQL the control plane for your agents. Tasks, policies,
permissions, memory, approvals, and execution history live together in the
database, where you can inspect and manage them with SQL.

Create an agent, connect a model, and follow its work from the first request
to the final result—including the tool calls, approval decisions, and errors
along the way.

## Why Allgres?

Running an agent means keeping track of more than its conversation.
What is it allowed to do? Which action needs approval? What happened before
a worker stopped? Is an external request safe to retry?

Allgres keeps the state and policies needed to answer these questions in
PostgreSQL. The database records the work and governs how it proceeds.

- **Inspect the work.** Query task state, execution history, and audit records
  with SQL.
- **Control execution.** Apply permissions and approval rules to queued
  actions, with checks at execution boundaries.
- **Handle uncertainty explicitly.** Track retries and pause ambiguous
  external mutations for human review.
- **Operate through familiar tools.** Use the dashboard or PostgreSQL
  functions to manage agents and their work.

## How it fits together

```text
Dashboard / SQL
      |
      v
PostgreSQL control plane
  ├─ Agents and task state
  ├─ Policies and permissions
  ├─ Queues and retry state
  ├─ Memory and tool definitions
  ├─ Human approvals
  └─ Execution history and audit records
      |
      v
Rust runtime workers
      |
      v
Model providers and external tools
```

PostgreSQL owns durable state and control decisions. Rust workers perform
external I/O and manage the runtime lifecycle. Model inference runs through
the provider you configure.

A PL/pgSQL state machine, a Rust/pgrx runtime, and a browser dashboard ship
as one PostgreSQL extension. No separate Node.js, Python, Redis, RabbitMQ,
or web-server service is required at runtime.

External API calls remain outside the database transaction: recording a
request in PostgreSQL does not make its remote effects atomic or guarantee
exactly-once execution.

Read the [architecture](docs/architecture.md) and
[security model](docs/security.md) for the execution boundaries.

> **Public alpha · `0.1.0-alpha.4`** — built for evaluation.
> Read the [known limitations](KNOWN_ISSUES.md) before using real data or
> exposing the dashboard. Report vulnerabilities through
> [private disclosure](SECURITY.md).

## Quick start

| Route | Best for | What you get |
| --- | --- | --- |
| [Docker](docs/deployment/docker.md) | A local trial in minutes | PostgreSQL 17 and Allgres in one container |
| [CNPG](docs/deployment/cnpg.md) | A CloudNativePG cluster | PostgreSQL 18 extension image and example manifests |
| [Source code](docs/deployment/source-install.md) | An existing PostgreSQL 16, 17, or 18 server | Build and install the extension with `make` |
| [RPM](docs/deployment/rpm.md) | Fedora 43 with PostgreSQL 18 | Download or build and install a native package |

### Docker: the fastest first run

```bash
git clone https://github.com/allgres/allgres-agent-dev.git
cd allgres-agent-dev
docker compose up -d --build
./scripts/bootstrap.sh
```

Open **http://127.0.0.1:8088**. The bootstrap script waits for health, creates a first admin, and runs an agent task against the built-in mock provider. For the newest published image, pull `ghcr.io/allgres/allgres-agent-dev:latest`; `:main` follows development commits, while `:v0.1.0-alpha.3` pins this release. See the [Docker guide](docs/deployment/docker.md) for `docker run`, persistence, and the production overlay.

After signing in, use the **Get started** steps on Home (connect a model, build a team, give it a first job). To connect a model, add a chat provider and run **Test connection** in Models & prices, choose a provider and model for the **general** agent, then open **General** and send a message. General is a direct conversation; **Team messages** uses `@agent-name` when you want to route a post to one or more agents. Agents without a model can be saved explicitly as inactive drafts. A new chat project requires an agent.

![Allgres dashboard on a fresh local install, showing the three setup steps and zero failed tasks](docs/images/dashboard-alpha.png)

*Fresh local install. The banner explains that API keys need `ALLGRES_SECRET_KEY` for encryption at rest; see [Secrets at rest](docs/security.md).*

### CNPG: add Allgres to your cluster

Build the extension image from the repository root, or use `ghcr.io/allgres/allgres-agent-dev-cnpg-ext:latest`. The [CNPG guide](docs/deployment/cnpg.md) and [`cnpg/cluster-example.yaml`](cnpg/cluster-example.yaml) show the `Cluster` and `Database` resources. This path requires the CNPG operator, PostgreSQL 18, and Kubernetes ImageVolume support. Alpha.2 passed 362 self-tests, worker startup, and the dashboard health check in an isolated Kubernetes 1.36/PostgreSQL 18 cluster; this release adds first-run Test connection, General assignment, and the health_monitor Agents-list fold.

### Source code: install into PostgreSQL you manage

```bash
git clone https://github.com/allgres/allgres-agent-dev.git
cd allgres-agent-dev
make install
ALLGRES_BOOTSTRAP_ADMIN_USER=admin ALLGRES_BOOTSTRAP_ADMIN_PASSWORD='choose-a-strong-password' make quickstart
```

Install the matching PostgreSQL server development package, C toolchain, and OpenSSL development files first. `make install` copies extension files; `make quickstart` configures a live database. The [source guide](docs/deployment/source-install.md) covers prerequisites, privileges, and a persistent `shared_preload_libraries` setup.

### RPM: package PostgreSQL 18

The [RPM guide](docs/deployment/rpm.md) finds the newest published Fedora 43/PostgreSQL 18 RPM automatically, and also covers building the package from source.

## Explore the documentation

- [SQL sandbox](docs/sql-sandbox.md) — how agent queries are parsed and run under an unprivileged role.
- [Memory and search](docs/memory-and-search.md) — agent discovery, `remember`/`recall`, and optional pgvector acceleration.
- [Chat and model setup](docs/chat-and-models.md) — connect providers and work with agents in the dashboard.
- [Conversations](docs/conversations.md) — one list for chats, project chats and rooms.
- [Canvas](docs/canvas.md) — arrange agents into teams, draw who may delegate to whom, grant skills, chat, and replay sessions on one board.
- [Audit log](docs/audit-log.md) — inspect consequential mutations and operator actions.

`pgcrypto` and `pgvector` are optional extensions; see [configuration](docs/configuration.md) and [security](docs/security.md) for the tradeoffs.

## Next work

The agreed improvement plan is in [docs/improvement-plan.md](docs/improvement-plan.md) (Korean). It records the discussion so far, the principles that bind it, and the order of work. Stages 0 to 3 are done; the rest has not been started. Each stage must pass the plan's validation scenarios before the next one begins:

0. **Safety fixes (done).**
   - Apply the delegation ceiling when a delegation line is drawn.
   - Refuse delegation to system agents.
   - List real functions in the permission picker.
   - Show the empty-board guide on a fresh install.
1. **People, approvals, and decision records (done).**
   - Give people roles and approval routing.
   - Register decision points as data.
   - Record every decision in PostgreSQL in Laya's official training format, whether or not Laya is connected.
2. **Dashboard UX (done).** Restructure the menus, add first-run guidance, and use one vocabulary.
3. **Connections (done)** ([design](docs/stage3-design.md); MCP server discovery, risk levels, OAuth sign-in, connection tests, model prices, the decision model connection, inbound events, and scheduled checks are in, see [MCP servers](docs/mcp-servers.md)).
   - One-step model, MCP (including OAuth), API, and decision-model connections.
   - Per-tool risk levels.
   - Inbound events.
   - Connection health.
   - Local MCP servers also run outside PostgreSQL.
4. **Capability creation.** A creator agent and its guide build PostgreSQL functions and procedures, or propose an MCP server when PostgreSQL cannot do the job.
5. **Team collaboration** ([design](docs/stage5-design.md); [rooms](docs/rooms.md) with manual, assisted and auto modes, [teams](docs/teams.md) are in. Stage 4 ([creator](docs/creator.md)) and stage 6 (optional [delegation](docs/delegation.md) to the decision model) are in too). Multiple group membership, team intake, and shared knowledge scopes.
6. **Optional Laya delegation.** Turn delegation on or off per decision point, using official Laya components only.
7. **Adaptive execution (started)** ([design](docs/adaptive-execution.md), Korean). In: [model steps](docs/procedures.md) inside procedures that do not hold up other work, schedules that run a procedure and fall back to the agent, [kinds of work](docs/work-kinds.md) whose results are judged, and trials that give a model step the [cheapest model that gets every case right](docs/procedures.md#a-cheaper-model-for-a-step). The creator agent [writes the procedure for a schedule's work](docs/work-kinds.md#turn-it-into-a-procedure), which is tried on past and new runs before a person approves it. When what it was proven under changes, or a model keeps being wrong, [the work goes back](docs/work-kinds.md#after-the-approval) until it is proven again. Work that takes different steps each time goes to the [cheapest model that does it right](docs/work-kinds.md#a-cheaper-model-for-the-agent). A procedure [calls outside functions](docs/procedures.md#outside-functions-fn_call) (web addresses and MCP tools), and a write is never sent twice by itself. Next: functions that run in other environments.

The principles stay fixed throughout:
- PostgreSQL owns state and control decisions.
- No model or external server runs inside PostgreSQL.
- Anything PostgreSQL functions and procedures cannot cover is added through MCP servers.

## Alpha status

The repository includes CI jobs for native PostgreSQL 16–18, Docker smoke tests, a CNPG extension-image build, browser navigation, and RPM build/lint. Check the repository's [Actions](https://github.com/allgres/allgres-agent-dev/actions) for the current commit's result. Local `nerdctl` checks passed for the Docker runtime and published Fedora RPM. The published CNPG image passed a live Kubernetes smoke test. The [readiness notes](docs/open-alpha-readiness.md) and [known issues](KNOWN_ISSUES.md) track remaining work.

## Known limitations

See [KNOWN_ISSUES.md](KNOWN_ISSUES.md) for current alpha limitations.

Want to see a real agent task? Try the [order-review example](examples/order-review/README.md). To contribute, start with [CONTRIBUTING.md](CONTRIBUTING.md). For deployment and backups, see the [deployment guides](docs/deployment/docker.md) [upgrade guide](docs/upgrading.md), and [backup guide](docs/backup-and-restore.md).

Apache-2.0. [License](LICENSE).
