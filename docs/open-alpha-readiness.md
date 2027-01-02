# Open alpha readiness

## Completed in the first hardening batch

- Session reads now distinguish ownership from agent assignment; operators retain monitoring access.
- Last-active-admin changes are serialized to prevent concurrent demotion or deactivation.
- Self-test failures include null results, and the frozen RPC catalog covers Capability operations.
- Capability discovery indexes Agents, Functions, Procedures, and plan templates with permission-first hybrid search, embedding provenance, audit events, and measurable outcomes.
- Capability execution continues through the existing permission and approval paths. Discovery never executes a candidate by itself.
- The Settings UI exposes index, embedding, draft, and search status. Provider forms save before OAuth starts and enforce supported provider purposes.
- The order-review example proves a generated Function and Procedure can build and execute under an Agent database role without an external service.
- Navigation now follows Dashboard / Chat (General, Projects, Approvals) / SQL / Settings. General combines conversation, `@agent-name` routing, and session history; Projects combines management and conversation. Regular users receive only their scoped Chat and Agent settings surfaces.
- User Provider/Model preferences are isolated per user and Agent; shared Agent defaults remain administrator-owned and are used by schedules and users without an override. The legacy all-Agent bulk overwrite UI and RPC have been removed, and direct calls to the compatibility SQL function now fail closed.
- Capability discovery now has explicit testing/review/publication states, immutable-published transition rules, version snapshots, operator publication, and rollback controls.

## Security fixes before the next alpha

Found in the review of 2026-10-23 and left on a branch until 2027-01. Each has a test that fails without it.

| Fix | Accepted when | State |
| --- | --- | --- |
| DNS rebinding | Without a dashboard token, a request under an unknown host name is refused on the pages and the API; `localhost` and IP addresses work | done: `src/tests.rs`, `scripts/smoke.sh` |
| Reserved Function names | No path creates or renames a Function to `http_get`, `http_request`, `mcp_call` or `plpgsql`, and an old row with such a name is never run in place of the built-in | done: `sql/selftest_security.sql`, `tests/legacy_reserved_name_row.sql` |
| Agent names that look alike | A second agent whose name differs only in case or outer spaces is refused, also by a direct insert | done: `sql/selftest_security.sql` |
| Revoking a grant | A host or delegation grant is revoked however its name is typed | done: `sql/selftest_security.sql` |
| Role names | The roles the extension creates in the cluster all start with `allgres_`, so it does not take over a role that is already there | done: `sql/selftest_security.sql` |
| Libraries | `cargo audit` reports no vulnerability in what is linked into the extension | done: nothing reported in the lock file but `serde_cbor`, unmaintained and required by pgrx |

Not changed: `permissions.grant` stays the operator's unrestricted tool (docs/canvas.md), so it does not apply the Canvas ceiling and may name a system agent.

## Logical backup

`pg_dump` left out 69 of 114 tables (users, conversations, rooms, decision records and more), and 4 of those it did include failed to restore because their rows collided with the seeded ones.

| Slice | Accepted when | State |
| --- | --- | --- |
| Every table is dumped | A new table is included without anyone listing it; `fn_selftest` fails if one is not | done: `sql/backup.sql`, `sql/selftest_security.sql` |
| An exact restore | Every dumped table has the same rows after the documented restore, a seeded row that was edited or deleted included, with no restore error | done: `scripts/backup_restore_test.sh`; on a new server, sign-in and an earlier conversation went on |
| Kept that way | CI dumps, restores and compares on PostgreSQL 16, 17 and 18 | in `.github/workflows/ci.yml`; run here on PostgreSQL 16 |

Not in a dump, on purpose: signed-in browser sessions (the table holds working tokens), OAuth sign-ins in progress, the per-transaction context of a local call, and the SQL function allowlist (the extension's own list). `prepare_restore` is a step of its own, because clearing rows must not happen unasked.

## Final alpha gates in progress

- Browser role, direct-navigation, keyboard, and mobile regression tests run against an isolated real dashboard.
- Capability publication consumes a durable, content-hash-bound contract evaluation; dashboard callers cannot supply a fabricated pass flag. A full isolated behavioral runner with representative fixtures and baseline comparison is still required before public alpha.
- Function source has immutable generations and non-destructive rollback alongside Procedure history. Capability rollback restores the underlying source generation.
- Recall@5, selection accuracy, first-try success, correction, reuse, execution latency, and remote fixed-call cost are derived from audited search/execution evidence.
- Stateful MCP initialization, session propagation, initialized notification, stateless compatibility fallback, error separation, OAuth refresh/reconnect state, and secret masking have implementation and existing SQL coverage. A local stateful MCP server transport regression passes; a full worker/SQL-to-MCP integration regression remains pending.
- CI passed source builds on PostgreSQL 16/17/18, Docker, CNPG extension image build, Fedora 43 PostgreSQL 18 RPM build/lint, and the remaining browser and fault-injection jobs for the public alpha commit.
- Local `nerdctl` verification passed: PostgreSQL 17 Docker build, extension self-test (361 passed, 0 failed), SQL smoke and mock end-to-end flow, PostgreSQL 18 CNPG extension-image build, and Fedora 43 RPM build/lint/install.
- Live CNPG verification passed on Kubernetes 1.36.4/containerd 2.3.2 with CNPG 1.30.0 and PostgreSQL 18.6: versioned image mounted, declarative `CREATE EXTENSION`, 361 self-tests, runtime worker, and dashboard health check. The published RPM also started PostgreSQL 18.6 in a disposable Fedora 43 container and passed 361 self-tests with optional `pgcrypto` installed. Multi-instance failover and a host service upgrade were not tested.

Artifact publication, remote deployment, and production database migration remain deliberately tag/operator controlled; readiness checks do not publish anything.
