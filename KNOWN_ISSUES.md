# Known limitations

Allgres `0.1.0-alpha.3` is a public alpha. Use it for evaluation and
development, not as the only copy of production data.

## Upgrade compatibility

The alpha does not provide extension upgrade scripts. Install it into a new
database. Until the first stable release, schema and API compatibility may
change between alpha versions.

### Role names

Builds before this one created cluster-wide roles named plain `operator`,
`worker` and `sandbox`. They are now `allgres_operator`, `allgres_worker` and
`allgres_sandbox`. Roles belong to the cluster, so dropping the extension or
its database leaves the old ones, and the new build does not touch them: they
may be yours. If only Allgres used them, remove them once the last older
database is gone: `DROP OWNED BY operator, worker, sandbox` in each database,
then `DROP ROLE operator, worker, sandbox`. A login that used `operator`, and
your own `GRANT ... TO sandbox` for agents, need the new name.

### Names an older database may hold

A Function named `http_get`, `http_request`, `mcp_call` or `plpgsql`, or two
agents whose names differ only in case or outer spaces, can no longer be
stored. Rename them in the old database before copying its data into a new one.

### Logical backups of older builds

`pg_dump` of a database created by an earlier build leaves out users,
conversations, rooms and most other tables. Back such an install up with
`pg_basebackup`. See [Backup and restore](docs/backup-and-restore.md).

## Deployment coverage

- PostgreSQL 16, 17, and 18 are covered by CI.
- The bundled Docker image uses PostgreSQL 17.
- The CNPG example requires PostgreSQL 18 and Kubernetes Image Volume support.
  It is an example manifest, not a production-ready Helm chart.
- A Fedora 43 / PostgreSQL 18 RPM is published with the alpha release. DEB
  packages and a general-purpose Kubernetes deployment chart are not available.

## Security posture

- The zero-configuration Docker setup is intentionally limited to loopback.
  Set a dashboard token, secret key, and strong PostgreSQL password before
  exposing it beyond a local machine.
- TLS termination and network policy are deployment responsibilities.
- `pgcrypto` is required to encrypt provider credentials at rest.
- The operator audit log records application-level actor information; retain
  PostgreSQL and platform audit logs for security investigations.

## Optional capabilities

- `pgvector` accelerates semantic search but is not required.
- Helm charts and a native package repository are planned after the alpha.

Please report defects through GitHub Issues. Report vulnerabilities using the
private process in [SECURITY.md](SECURITY.md).
