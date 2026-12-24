#!/usr/bin/env bash
# Validate only the lab's initial root password before calling the official
# image's entrypoint. This file must never log, rewrite, or interpolate a secret.
set -euo pipefail

# The lab mounts the default MySQL data directory at /var/lib/mysql. The
# official entrypoint also skips initialization when its mysql system
# directory exists. Existing credentials remain governed by the database.
if [[ ( "${1:-}" == mysqld || "${1:-}" == -* ) && ! -d /var/lib/mysql/mysql ]]; then
    password="${MYSQL_ROOT_PASSWORD:-}"
    if [[ -z "$password" || "$password" =~ ^[[:space:]]*$ ]]; then
        printf '%s\n' 'Initialization password rejected: choose a non-blank value in .env.' >&2
        exit 64
    fi
    if [[ "$password" == *"'"* || "$password" == *\\* || "$password" =~ [[:cntrl:]] ]]; then
        printf '%s\n' 'Initialization password rejected: apostrophes, backslashes and control characters are unsupported in this lab; choose a fresh long random hexadecimal value.' >&2
        exit 64
    fi
    unset password
fi

# Preserve the image's root-to-mysql user switch, initialization, signal
# handling and command-line arguments. Do not initialize the database here.
exec /usr/local/bin/docker-entrypoint.sh "$@"
