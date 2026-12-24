# MySQL on Docker

A small learning lab that runs a persistent MySQL 8.4 LTS database with Docker Compose. The database is published on the local machine only, not on all network interfaces.

## Requirements

- Docker Engine or Docker Desktop with the Compose v2 plugin (`docker compose`)
- Port 3306 available on the host's loopback interface

## Quick start

From the repository directory, copy the example environment file:

```sh
cp .env.example .env
```

On PowerShell, use `Copy-Item .env.example .env` instead. Edit `.env` and set `MYSQL_ROOT_PASSWORD` to a new, strong, unique password (48 randomly generated hexadecimal characters are a reliable choice for a new lab). Compose refuses to start the service when the password is missing or empty. Single-quoted values preserve literal dollar signs and other supported special characters; the CI test checks dollar signs, spaces, hash, ampersand, semicolon, and command-substitution-looking text without executing it. **Avoid apostrophes in new lab passwords:** the official MySQL 8.4.13 image's initialization was observed to fail with SQL error 1064 for an escaped apostrophe, even though Compose parsed the value correctly. Do not commit `.env` or share resolved Compose output; it can contain your password. Use the quiet validation command below.

```sh
docker compose config --quiet
docker compose up -d
docker compose logs -f mysql
```

Wait until MySQL reports it is ready for connections, then press Ctrl+C to exit the log view (MySQL keeps running).

## Connect and verify

Run the MySQL client inside the container and enter the password at the prompt:

```sh
docker compose exec mysql mysql -uroot -p
```

```sql
SELECT VERSION();
EXIT;
```

The host endpoint is `127.0.0.1:3306`; a client in another Compose service on the same project network should use the service name `mysql` instead of a fixed container IP. Create a separate least-privilege database user for applications rather than using root.

## Data and cleanup

Data stays in `./mysql/mysql/`, mapped to MySQL's data directory. This directory is ignored by Git and survives container removal.

```sh
docker compose stop   # Stop the database container
docker compose up -d  # Start it again
docker compose down   # Remove the container/network but keep the data
```

To reset this disposable lab, stop and remove the container, back up anything important, then manually remove the local `./mysql/mysql/` data directory. This deletes the database permanently; it is not required for normal shutdown. `docker compose down -v` does not delete this bind-mounted directory.

**Existing data:** back up any previous database before changing image versions. Do not start MySQL 8.4 against data files from an incompatible version; follow MySQL's supported migration path. The root password variable initializes a new database; editing it later does not rotate an existing user's password. If a password from an older revision of this repository was ever used outside a disposable lab, rotate it wherever it was reused. Older commits may still contain it.

## Regression tests

The [CI regression](.github/workflows/smoke.yml) uses temporary projects on a disposable standard GitHub-hosted runner. It checks missing/empty passwords, exact literal credential handling, actual authentication and loopback handshake, expected primary-/foreign-key errors, transactional rollback, and data surviving restart, stop/start and container recreation. It also reproduces the behavior that updating `.env` does not rotate an initialized root user's password, plus the upstream apostrophe initialization limitation. It does not test arbitrary host configurations, arbitrary password characters, existing-version migrations, or production performance.

## Scope

This is a local learning example, not a production deployment. It uses the official `mysql:8.4` LTS image family rather than the floating `latest` tag; patch releases may change over time. Local environment variables can be seen by users with access to the Docker daemon. Production deployments need managed secrets, restricted users, backups, networking and monitoring.

[MySQL official image documentation](https://hub.docker.com/_/mysql) · [MySQL 8.4 reference manual](https://dev.mysql.com/doc/refman/8.4/en/)
