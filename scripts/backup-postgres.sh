#!/usr/bin/env bash
# Creates a restricted PostgreSQL custom-format backup and validates its archive listing.
set -Eeuo pipefail

# Resolve the repository root so relative environment and backup paths are predictable.
REPO_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
cd "$REPO_ROOT"

# Allow callers to select a credentials file without changing the Compose configuration.
ENV_FILE="${ENV_FILE:-.env}"
# Accept an explicit backup directory, then fall back to the repository backup folder.
BACKUP_DIR="${1:-${BACKUP_DIR:-$REPO_ROOT/backups}}"

# Require the configured credentials before invoking the database container.
if [[ ! -f "$ENV_FILE" ]]; then
  echo "[ERROR] Environment file not found: $ENV_FILE" >&2
  echo "Copy .env.example to .env and set database credentials first." >&2
  exit 2
fi

# Restrict backup file permissions and create a private destination directory.
umask 077
mkdir -p "$BACKUP_DIR"
chmod 700 "$BACKUP_DIR"

# Use a UTC timestamp to make each archive name unique and easy to sort.
timestamp="$(date -u +%Y%m%dT%H%M%SZ)"
backup_file="$BACKUP_DIR/somnguard-${timestamp}.dump"
# Reuse the selected environment file for all database container commands.
compose=(docker compose --env-file "$ENV_FILE")

# Stream a custom-format dump from PostgreSQL directly into the destination archive.
echo "[INFO] Creating custom-format PostgreSQL backup at $backup_file"
"${compose[@]}" exec -T postgres sh -ec \
  'pg_dump --format=custom --no-owner --no-acl --username="$POSTGRES_USER" --dbname="$POSTGRES_DB"' \
  > "$backup_file"

# Reject empty output before validating and recording the archive checksum.
if [[ ! -s "$backup_file" ]]; then
  echo "[ERROR] Backup file is empty." >&2
  rm -f -- "$backup_file"
  exit 1
fi

"${compose[@]}" exec -T postgres pg_restore --list < "$backup_file" >/dev/null
sha256sum "$backup_file" > "$backup_file.sha256"

echo "[OK] Backup created and archive listing validated: $backup_file"
