<p align="center">
  <img src="assets/database-hero.svg" width="100%" alt="MySQL on Docker — local MySQL 8.4 Compose lab with guarded fresh startup, one official MySQL service, loopback-only host access and persistent storage.">
</p>

# MySQL on Docker

**A persistent MySQL 8.4 LTS database in one Compose service.** Designed for a local learning environment: no cloud account, no custom image, no network-wide port exposure.

| Local endpoint | Data | Startup safety |
|---|---|---|
| `127.0.0.1:3306` | `./mysql/mysql/` survives container removal | Fresh password guard + wait-aware health check |

[Quick start](#quick-start) · [Architecture](#how-startup-works) · [Regression tests](#regression-tests)

## Requirements

- Docker Engine or Docker Desktop with the Compose v2 plugin (`docker compose`)
- Port 3306 available on the host's loopback interface

## Quick start

From the repository directory, copy the example environment file:

```sh
cp .env.example .env
```

On PowerShell, use `Copy-Item .env.example .env` instead. Edit `.env` and set `MYSQL_ROOT_PASSWORD` to a new, strong, unique password (48 randomly generated hexadecimal characters are a reliable choice for a new lab). Compose rejects a missing or empty password before it creates a container. Single-quoted values preserve literal dollar signs and other supported special characters; CI checks dollar signs, spaces, hash, ampersand, semicolon, and command-substitution-looking text without executing it.

For a fresh lab, avoid apostrophes, backslashes, control characters, and whitespace-only passwords; a long random hexadecimal value is the simplest reliable option.

Do not commit `.env` or share resolved Compose output; it can contain your password. Use quiet validation and the wait-aware start below.

```sh
docker compose config --quiet
docker compose up -d --wait --wait-timeout 120
docker compose ps
```

The wait-aware start returns an error if the guard rejects the value or the database does not become healthy. Plain `docker compose up -d` still uses the guard but can report that the container started before it immediately exits. The TCP health check only confirms that MySQL responds; it does not verify authentication and intentionally does not reuse an initialization password. Use the client login below to verify credentials. Inspect the guard's generic diagnostic with `docker compose logs mysql` if needed.

## How startup works

```mermaid
flowchart TD
    C["Docker Compose + local .env"] --> G{"Read-only guard: new database?"}
    G -->|"Fresh data: supported password"| E["Official MySQL entrypoint"]
    G -->|"Existing system data: no initialization"| E
    G -->|"Fresh data: unsupported password"| X["Exit 64, no MySQL initialization"]
    E --> M["MySQL 8.4 server"]
    M --> D[("Persistent bind mount")]
    L["Local client :3306"] --> M
```

For **fresh database initialization**, a read-only [password guard](mysql-password-guard.sh) rejects apostrophes, backslashes, control characters, and whitespace-only values without printing them. An escaped apostrophe was observed to cause SQL error 1064 in the [official MySQL 8.4.13 image](https://github.com/DanielP33/mysql-docker/actions/runs/51604252948), despite correct Compose parsing; other characters with SQL escaping or control semantics are conservatively excluded. The guard does not change the supplied password, write data files, or reimplement setup; it delegates the original command to the official entrypoint. An unsupported new password exits with code 64 before MySQL begins initializing. Use a long random hexadecimal password instead.

The guard checks only the default data-directory mount used by this lab and delegates to the original MySQL image. It is not a custom initialization process.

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
docker compose up -d --wait --wait-timeout 120  # Start it again
docker compose down   # Remove the container/network but keep the data
```

To reset this disposable lab, stop and remove the container, back up anything important, then manually remove the local `./mysql/mysql/` data directory. This deletes the database permanently; it is not required for normal shutdown. `docker compose down -v` does not delete this bind-mounted directory.

**Existing data:** back up any previous database before changing image versions. Do not start MySQL 8.4 against data files from an incompatible version; follow MySQL's supported migration path. The root password variable initializes a new database; editing it later does not rotate an existing user's password. The guard skips its fresh-initialization character restriction when the official image's system database directory already exists; it does not reset or change existing credentials. If you have data from a failed previous initialization, do not delete it based solely on a guard error; back up and inspect it first. If a password from an older revision of this repository was ever used outside a disposable lab, rotate it wherever it was reused. Older commits may still contain it.

## Regression tests

The [CI regression](.github/workflows/smoke.yml) uses temporary projects on a disposable standard GitHub-hosted runner. An [actual official-image run on MySQL 8.4.13](https://github.com/DanielP33/mysql-docker/actions/runs/51607226290) passed the application and guard checks below; see [Actions](https://github.com/DanielP33/mysql-docker/actions) for the latest run. It checks missing/empty passwords, exact literal credential handling, actual authentication and loopback handshake, expected primary-/foreign-key errors, transactional rollback, and data surviving restart, stop/start and container recreation. It also tests explicit fresh-initialization rejection of apostrophes, backslashes, control characters and whitespace-only input (guard exits before the official MySQL setup, without leaking the value or initializing system data). A new `.env` value does not rotate an initialized user's password, including a quote-containing value ignored on an existing data directory. The earlier CI run reproduced the upstream apostrophe limitation; the guard regression no longer deliberately sends the bad password into MySQL setup. It does not test arbitrary host configurations, arbitrary password characters, existing-version migrations, or production performance.

## Scope

This is a local learning example, not a production deployment. It uses the official `mysql:8.4` LTS image family rather than the floating `latest` tag; patch releases may change over time. The small guard assumes this lab's default data-directory mount and Bash-based official image. It is not a general-purpose password-policy system. Local environment variables can be seen by users with access to the Docker daemon. Production deployments need managed secrets, restricted users, backups, networking and monitoring.

[MySQL official image documentation](https://hub.docker.com/_/mysql) · [MySQL 8.4 reference manual](https://dev.mysql.com/doc/refman/8.4/en/)
