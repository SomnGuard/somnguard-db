#!/usr/bin/env bash
# scripts/verify-rollback.sh
#
# Verifies the complete Liquibase migration lifecycle:
#   1. The changelog passes validation.
#   2. Every changeset can be applied.
#   3. Every applied changeset can be rolled back.
#   4. The changesets can be applied again after rollback.
#
# Requires Docker, Docker Compose v2, and the postgres and liquibase services.
#
# Uses a temporary environment file instead of the real .env file.

set -Eeuo pipefail

# Give this verification run an isolated Compose project and health-check deadline.
PORT="${PORT:-54333}"
PROJECT="somnguard-rollback-test-${BASHPID:-$$}-$(date +%s)"
HEALTH_TIMEOUT="${HEALTH_TIMEOUT:-90}"

# Resolve the repository root and keep temporary configuration and evidence with the run.
REPO_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
cd "$REPO_ROOT"

TMP_ENV="$(mktemp)"
EVIDENCE_LOG="$REPO_ROOT/rollback-evidence.log"

# Use dedicated test credentials so all Liquibase operations target the temporary database.
TEST_DB="somnguard_test"
TEST_USER="somnguard_test_user"
TEST_PASS="Tst_$(cat /proc/sys/kernel/random/uuid 2>/dev/null | cut -c1-12 || echo "rollback")!"

cat > "$TMP_ENV" <<EOF
POSTGRES_DB=$TEST_DB
POSTGRES_USER=$TEST_USER
POSTGRES_PASSWORD=$TEST_PASS
POSTGRES_PORT=$PORT
COMPOSE_PROJECT_NAME=$PROJECT
DATABASE_NETWORK=$PROJECT
EOF

# Run Docker Compose with this verification run's isolated environment and project name.
compose() {
  docker compose \
    --env-file "$TMP_ENV" \
    -p "$PROJECT" \
    "$@"
}

# Remove temporary containers and files, then return the verification result.
cleanup() {
  local rc=$?

  echo
  echo "=== Cleanup ==="

  compose down -v --remove-orphans >/dev/null 2>&1 || true
  rm -f "$TMP_ENV"

  if [[ "$rc" -eq 0 ]]; then
    echo "[OK] Rollback verification completada."
    echo "[OK] Evidencia: $EVIDENCE_LOG"
  else
    echo "[FAIL] Rollback verification FALLÓ."
    echo "[INFO] Evidencia: $EVIDENCE_LOG"
  fi

  exit "$rc"
}

# Ensure temporary resources are removed on both success and failure.
trap cleanup EXIT

echo "# Rollback evidence - $(date -Is)" > "$EVIDENCE_LOG"
echo "# Project=$PROJECT Port=$PORT" >> "$EVIDENCE_LOG"

echo "============================================="
echo " Somnguard - Liquibase Rollback Verification"
echo "============================================="
echo "Project : $PROJECT"
echo "Port    : $PORT"

# -------------------------------------------------------------------
# 1. Check required tools
# -------------------------------------------------------------------

echo
echo "=== 1. Validando Docker ==="

docker --version
docker compose version

# -------------------------------------------------------------------
# 2. Build the Liquibase runner
# -------------------------------------------------------------------

echo
echo "=== 2. Build Liquibase ==="

compose build liquibase

# -------------------------------------------------------------------
# 3. Start PostgreSQL
# -------------------------------------------------------------------

echo
echo "=== 3. Levantando PostgreSQL ==="

compose up -d postgres

echo "Esperando PostgreSQL healthy..."

deadline=$(( $(date +%s) + HEALTH_TIMEOUT ))

# Poll container health until PostgreSQL is ready or the configured deadline expires.
while true; do
  if [[ "$(date +%s)" -ge "$deadline" ]]; then
    echo "[FAIL] PostgreSQL no estuvo healthy dentro de ${HEALTH_TIMEOUT}s."
    exit 1
  fi

  STATUS="$(
    docker inspect \
      --format '{{.State.Health.Status}}' \
      "${PROJECT}-postgres-1" 2>/dev/null || echo "starting"
  )"

  echo "  health: $STATUS"

  case "$STATUS" in
    healthy)
      break
      ;;
    unhealthy)
      echo "[FAIL] PostgreSQL unhealthy."
      exit 1
      ;;
  esac

  sleep 3
done

echo "[OK] PostgreSQL healthy."

# -------------------------------------------------------------------
# 4. Validate the Liquibase changelog
# -------------------------------------------------------------------

echo
echo "=== 4. liquibase validate ==="

compose run --rm liquibase validate \
  2>&1 | tee -a "$EVIDENCE_LOG"

echo "[OK] validate"

# -------------------------------------------------------------------
# 5. Apply all changesets
# -------------------------------------------------------------------

echo
echo "=== 5. liquibase update ==="

compose run --rm liquibase update \
  2>&1 | tee -a "$EVIDENCE_LOG"

echo "[OK] update"

# -------------------------------------------------------------------
# 6. Count the deployed changesets
# -------------------------------------------------------------------

echo
echo "=== 6. Contando changesets desplegados ==="

COUNT_BEFORE="$(
  compose exec -T postgres \
    psql \
      -U "$TEST_USER" \
      -d "$TEST_DB" \
      -t -A \
      -c "SELECT COUNT(*) FROM databasechangelog;" |
    tr -d '[:space:]'
)"

echo "Changesets desplegados: $COUNT_BEFORE"
echo "COUNT_BEFORE=$COUNT_BEFORE" >> "$EVIDENCE_LOG"

if ! [[ "$COUNT_BEFORE" =~ ^[0-9]+$ ]]; then
  echo "[FAIL] No se pudo determinar DATABASECHANGELOG count."
  exit 1
fi

if [[ "$COUNT_BEFORE" -eq 0 ]]; then
  echo "[FAIL] No hay changesets desplegados."
  exit 1
fi

# -------------------------------------------------------------------
# 7. Review migration history
# -------------------------------------------------------------------

echo
echo "=== 7. Liquibase history ==="

compose run --rm liquibase history \
  2>&1 | tee -a "$EVIDENCE_LOG"

# -------------------------------------------------------------------
# 8. Preview the rollback SQL
# -------------------------------------------------------------------

echo
echo "=== 8. Preview rollback SQL ==="

compose run --rm liquibase rollback-count-sql "$COUNT_BEFORE" \
  2>&1 | tee -a "$EVIDENCE_LOG"

echo "[OK] rollback-count-sql"

# -------------------------------------------------------------------
# 9. Roll back all changesets
# -------------------------------------------------------------------

echo
echo "=== 9. Ejecutando rollback de $COUNT_BEFORE changesets ==="

compose run --rm liquibase rollback-count "$COUNT_BEFORE" \
  2>&1 | tee -a "$EVIDENCE_LOG"

echo "[OK] rollback"

# -------------------------------------------------------------------
# 10. Confirm that no changesets remain deployed
# -------------------------------------------------------------------

echo
echo "=== 10. Verificando DATABASECHANGELOG después del rollback ==="

COUNT_AFTER="$(
  compose exec -T postgres \
    psql \
      -U "$TEST_USER" \
      -d "$TEST_DB" \
      -t -A \
      -c "SELECT COUNT(*) FROM databasechangelog;" |
    tr -d '[:space:]'
)"

echo "Antes : $COUNT_BEFORE"
echo "Después: $COUNT_AFTER"

echo "COUNT_AFTER_ROLLBACK=$COUNT_AFTER" >> "$EVIDENCE_LOG"

if [[ "$COUNT_AFTER" != "0" ]]; then
  echo "[FAIL] El rollback no dejó DATABASECHANGELOG vacío."
  exit 1
fi

echo "[OK] Todos los changesets fueron revertidos."

# -------------------------------------------------------------------
# 11. Re-apply all changesets
# -------------------------------------------------------------------

echo
echo "=== 11. Re-aplicando changesets ==="

compose run --rm liquibase update \
  2>&1 | tee -a "$EVIDENCE_LOG"

echo "[OK] Re-update"

# -------------------------------------------------------------------
# 12. Confirm that re-application restored the changeset count
# -------------------------------------------------------------------

echo
echo "=== 12. Verificando re-aplicación ==="

COUNT_REAPPLY="$(
  compose exec -T postgres \
    psql \
      -U "$TEST_USER" \
      -d "$TEST_DB" \
      -t -A \
      -c "SELECT COUNT(*) FROM databasechangelog;" |
    tr -d '[:space:]'
)"

echo "Original : $COUNT_BEFORE"
echo "Reapply  : $COUNT_REAPPLY"

echo "COUNT_AFTER_REAPPLY=$COUNT_REAPPLY" >> "$EVIDENCE_LOG"

if [[ "$COUNT_REAPPLY" != "$COUNT_BEFORE" ]]; then
  echo "[FAIL] La cantidad de changesets después del re-update no coincide."
  exit 1
fi

echo "[OK] Todos los changesets pudieron reaplicarse."

# -------------------------------------------------------------------
# 13. Report the final migration status
# -------------------------------------------------------------------

echo
echo "=== 13. liquibase status --verbose ==="

compose run --rm liquibase status --verbose \
  2>&1 | tee -a "$EVIDENCE_LOG"

echo
# Confirm that the re-applied changelog still passes validation.
echo "=== 14. liquibase validate final ==="

compose run --rm liquibase validate \
  2>&1 | tee -a "$EVIDENCE_LOG"

echo
echo "============================================="
echo " OK"
echo " Todos los changesets:"
echo "   - fueron aplicados"
echo "   - fueron revertidos"
echo "   - fueron reaplicados"
echo "============================================="
