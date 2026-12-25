# Developer validation

Run local commands from the repository root.

## Regression tests

The [CI regression](../.github/workflows/smoke.yml) uses temporary projects on a disposable standard GitHub-hosted runner. An [actual official-image run on MySQL 8.4.13](https://github.com/DanielP33/mysql-docker/actions/runs/51607226290) passed the application and guard checks below; see [Actions](https://github.com/DanielP33/mysql-docker/actions) for the latest run. It checks missing/empty passwords, exact literal credential handling, actual authentication and loopback handshake, expected primary-/foreign-key errors, transactional rollback, and data surviving restart, stop/start and container recreation. It also tests explicit fresh-initialization rejection of apostrophes, backslashes, control characters and whitespace-only input (guard exits before the official MySQL setup, without leaking the value or initializing system data). A new `.env` value does not rotate an initialized user's password, including a quote-containing value ignored on an existing data directory. The earlier CI run reproduced the upstream apostrophe limitation; the guard regression no longer deliberately sends the bad password into MySQL setup. It does not test arbitrary host configurations, arbitrary password characters, existing-version migrations, or production performance.
