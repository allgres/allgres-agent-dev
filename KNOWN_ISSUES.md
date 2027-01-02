# Known limitations

Allgres `0.1.0-alpha.4` is a public alpha. Use it for evaluation and
development, not as the only copy of production data.

## Upgrade compatibility

A database made by 0.1.0-alpha.3 is brought up to date with `ALTER EXTENSION
allgres UPDATE` ([Upgrading](docs/upgrading.md)). Earlier alphas, and builds of
the development branch between releases, have no upgrade. Until the first stable
release, schema and API compatibility may change between alpha versions.

### Role names

Up to 0.1.0-alpha.3 the cluster-wide roles were named plain `operator`, `worker`
and `sandbox`. An upgrade keeps what was given to them working and leaves them in
the cluster; [Upgrading](docs/upgrading.md#from-010-alpha3) says how to remove
them. Dropping the extension or its database leaves them too.

### Logical backups of 0.1.0-alpha.3

`pg_dump` of a database that is still at 0.1.0-alpha.3 leaves out users,
conversations and most other tables. Back it up with `pg_basebackup`. After the
upgrade `pg_dump` takes everything. See
[Backup and restore](docs/backup-and-restore.md).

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
