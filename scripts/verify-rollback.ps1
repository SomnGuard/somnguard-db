# scripts/verify-rollback.ps1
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

$ErrorActionPreference = "Stop"

# Give this verification run an isolated Compose project and health-check deadline.
$PORT = if ($env:PORT) { $env:PORT } else { "54333" }
$PROJECT = "somnguard-rollback-test-$([guid]::NewGuid().ToString('N'))"
$HEALTH_TIMEOUT = if ($env:HEALTH_TIMEOUT) { [int]$env:HEALTH_TIMEOUT } else { 90 }

# Resolve the repository root and keep temporary configuration and evidence with the run.
$REPO_ROOT = Split-Path -Parent (Split-Path -Parent $MyInvocation.MyCommand.Path)
Set-Location $REPO_ROOT

$TMP_ENV = Join-Path $env:TEMP ("somnguard-rollback-" + [guid]::NewGuid().ToString() + ".env")
$EVIDENCE_LOG = Join-Path $REPO_ROOT "rollback-evidence.log"

# Use dedicated test credentials so all Liquibase operations target the temporary database.
$TEST_DB = "somnguard_test"
$TEST_USER = "somnguard_test_user"
$TEST_PASS = "Tst_" + ([guid]::NewGuid().ToString("N").Substring(0,12)) + "!"

@"
POSTGRES_DB=$TEST_DB
POSTGRES_USER=$TEST_USER
POSTGRES_PASSWORD=$TEST_PASS
POSTGRES_PORT=$PORT
COMPOSE_PROJECT_NAME=$PROJECT
DATABASE_NETWORK=$PROJECT
"@ | Set-Content -Path $TMP_ENV -Encoding UTF8

# Run Docker Compose with this verification run's isolated environment and project name.
function Invoke-Compose {
    param(
        [Parameter(Mandatory = $true)]
        [string[]]$Arguments
    )

    Write-Host "  > docker compose $($Arguments -join ' ')"

    & docker compose `
        --env-file $TMP_ENV `
        -p $PROJECT `
        @Arguments

    if ($LASTEXITCODE -ne 0) {
        throw "docker compose falló con código $LASTEXITCODE"
    }
}

# Run Docker Compose and return captured output for the evidence log.
function Invoke-ComposeCapture {
    param(
        [Parameter(Mandatory = $true)]
        [string[]]$Arguments
    )

    $output = & docker compose `
        --env-file $TMP_ENV `
        -p $PROJECT `
        @Arguments 2>&1

    if ($LASTEXITCODE -ne 0) {
        throw "docker compose falló con código $LASTEXITCODE`n$output"
    }

    return ($output | Out-String).Trim()
}

# Append command output to the rollback verification evidence file.
function Add-Evidence {
    param(
        [Parameter(Mandatory = $true)]
        [string]$Text
    )

    $Text | Tee-Object -FilePath $EVIDENCE_LOG -Append
}

# Remove temporary containers and files, then exit with the verification result.
function Cleanup {
    param(
        [int]$ExitCode
    )

    Write-Host ""
    Write-Host "=== Cleanup ==="

    try {
        & docker compose `
            --env-file $TMP_ENV `
            -p $PROJECT `
            down -v --remove-orphans 2>&1 | Out-Null
    }
    catch {
        # Ignore cleanup failures so they do not replace the verification result.
    }

    if (Test-Path $TMP_ENV) {
        Remove-Item -Force $TMP_ENV -ErrorAction SilentlyContinue
    }

    if ($ExitCode -eq 0) {
        Write-Host "[OK] Rollback verification completada."
        Write-Host "[OK] Evidencia: $EVIDENCE_LOG"
    }
    else {
        Write-Host "[FAIL] Rollback verification FALLÓ."
        Write-Host "[INFO] Evidencia: $EVIDENCE_LOG"
    }

    exit $ExitCode
}

try {
    "# Rollback evidence - $(Get-Date -Format o)" | Set-Content $EVIDENCE_LOG
    "# Project=$PROJECT Port=$PORT" | Add-Content $EVIDENCE_LOG

    Write-Host "============================================="
    Write-Host " Somnguard - Liquibase Rollback Verification"
    Write-Host "============================================="
    Write-Host "Project : $PROJECT"
    Write-Host "Port    : $PORT"

    # ----------------------------------------------------------------
    # 1. Check required tools
    # ----------------------------------------------------------------

    Write-Host ""
    Write-Host "=== 1. Validando Docker ==="

    & docker --version
    if ($LASTEXITCODE -ne 0) {
        throw "Docker no está disponible."
    }

    & docker compose version
    if ($LASTEXITCODE -ne 0) {
        throw "Docker Compose no está disponible."
    }

    # ----------------------------------------------------------------
    # 2. Build the Liquibase runner
    # ----------------------------------------------------------------

    Write-Host ""
    Write-Host "=== 2. Build Liquibase ==="

    Invoke-Compose @("build", "liquibase")

    # ----------------------------------------------------------------
    # 3. Start PostgreSQL
    # ----------------------------------------------------------------

    Write-Host ""
    Write-Host "=== 3. Levantando PostgreSQL ==="

    Invoke-Compose @("up", "-d", "postgres")

    Write-Host "Esperando PostgreSQL healthy..."

    $deadline = (Get-Date).AddSeconds($HEALTH_TIMEOUT)

    # Poll container health until PostgreSQL is ready or the configured deadline expires.
    while ($true) {

        if ((Get-Date) -ge $deadline) {
            throw "PostgreSQL no estuvo healthy dentro de ${HEALTH_TIMEOUT}s."
        }

        $containerName = "${PROJECT}-postgres-1"

        try {
            $status = (& docker inspect `
                --format '{{.State.Health.Status}}' `
                $containerName 2>$null).Trim()
        }
        catch {
            $status = "starting"
        }

        if ([string]::IsNullOrWhiteSpace($status)) {
            $status = "starting"
        }

        Write-Host "  health: $status"

        switch ($status) {
            "healthy" {
            }

            "unhealthy" {
                throw "PostgreSQL unhealthy."
            }
        }

        if ($status -eq "healthy") {
            break
        }

        Start-Sleep -Seconds 3
    }

    Write-Host "[OK] PostgreSQL healthy."

    # ----------------------------------------------------------------
    # 4. Validate the Liquibase changelog
    # ----------------------------------------------------------------

    Write-Host ""
    Write-Host "=== 4. liquibase validate ==="

    $output = Invoke-ComposeCapture @("run", "--rm", "liquibase", "validate")
    Add-Evidence $output

    Write-Host "[OK] validate"

    # ----------------------------------------------------------------
    # 5. Apply all changesets
    # ----------------------------------------------------------------

    Write-Host ""
    Write-Host "=== 5. liquibase update ==="

    $output = Invoke-ComposeCapture @("run", "--rm", "liquibase", "update")
    Add-Evidence $output

    Write-Host "[OK] update"

    # ----------------------------------------------------------------
    # 6. Count the deployed changesets
    # ----------------------------------------------------------------

    Write-Host ""
    Write-Host "=== 6. Contando changesets desplegados ==="

    $countBefore = Invoke-ComposeCapture @(
        "exec",
        "-T",
        "postgres",
        "psql",
        "-U", $TEST_USER,
        "-d", $TEST_DB,
        "-t",
        "-A",
        "-c", "SELECT COUNT(*) FROM databasechangelog;"
    )

    $countBefore = $countBefore.Trim()

    Write-Host "Changesets desplegados: $countBefore"
    Add-Content $EVIDENCE_LOG "COUNT_BEFORE=$countBefore"

    if ($countBefore -notmatch '^\d+$') {
        throw "No se pudo determinar DATABASECHANGELOG count."
    }

    if ([int]$countBefore -eq 0) {
        throw "No hay changesets desplegados."
    }

    # ----------------------------------------------------------------
    # 7. Review migration history
    # ----------------------------------------------------------------

    Write-Host ""
    Write-Host "=== 7. Liquibase history ==="

    $output = Invoke-ComposeCapture @("run", "--rm", "liquibase", "history")
    Add-Evidence $output

    # ----------------------------------------------------------------
    # 8. Preview the rollback SQL
    # ----------------------------------------------------------------

    Write-Host ""
    Write-Host "=== 8. Preview rollback SQL ==="

    $output = Invoke-ComposeCapture @(
        "run",
        "--rm",
        "liquibase",
        "rollback-count-sql",
        $countBefore
    )

    Add-Evidence $output

    Write-Host "[OK] rollback-count-sql"

    # ----------------------------------------------------------------
    # 9. Roll back all changesets
    # ----------------------------------------------------------------

    Write-Host ""
    Write-Host "=== 9. Ejecutando rollback de $countBefore changesets ==="

    $output = Invoke-ComposeCapture @(
        "run",
        "--rm",
        "liquibase",
        "rollback-count",
        $countBefore
    )

    Add-Evidence $output

    Write-Host "[OK] rollback"

    # ----------------------------------------------------------------
    # 10. Confirm the DATABASECHANGELOG state
    # ----------------------------------------------------------------

    Write-Host ""
    Write-Host "=== 10. Verificando DATABASECHANGELOG después del rollback ==="

    $countAfter = Invoke-ComposeCapture @(
        "exec",
        "-T",
        "postgres",
        "psql",
        "-U", $TEST_USER,
        "-d", $TEST_DB,
        "-t",
        "-A",
        "-c", "SELECT COUNT(*) FROM databasechangelog;"
    )

    $countAfter = $countAfter.Trim()

    Write-Host "Antes : $countBefore"
    Write-Host "Después: $countAfter"

    Add-Content $EVIDENCE_LOG "COUNT_AFTER_ROLLBACK=$countAfter"

    if ($countAfter -ne "0") {
        throw "El rollback no dejó DATABASECHANGELOG vacío."
    }

    Write-Host "[OK] Todos los changesets fueron revertidos."

    # ----------------------------------------------------------------
    # 11. Re-apply all changesets
    # ----------------------------------------------------------------

    Write-Host ""
    Write-Host "=== 11. Re-aplicando changesets ==="

    $output = Invoke-ComposeCapture @("run", "--rm", "liquibase", "update")
    Add-Evidence $output

    Write-Host "[OK] Re-update"

    # ----------------------------------------------------------------
    # 12. Confirm that re-application restored the changeset count
    # ----------------------------------------------------------------

    Write-Host ""
    Write-Host "=== 12. Verificando re-aplicación ==="

    $countReapply = Invoke-ComposeCapture @(
        "exec",
        "-T",
        "postgres",
        "psql",
        "-U", $TEST_USER,
        "-d", $TEST_DB,
        "-t",
        "-A",
        "-c", "SELECT COUNT(*) FROM databasechangelog;"
    )

    $countReapply = $countReapply.Trim()

    Write-Host "Original : $countBefore"
    Write-Host "Reapply  : $countReapply"

    Add-Content $EVIDENCE_LOG "COUNT_AFTER_REAPPLY=$countReapply"

    if ($countReapply -ne $countBefore) {
        throw "La cantidad de changesets después del re-update no coincide."
    }

    Write-Host "[OK] Todos los changesets pudieron reaplicarse."

    # ----------------------------------------------------------------
    # 13. Report the final migration status
    # ----------------------------------------------------------------

    Write-Host ""
    Write-Host "=== 13. liquibase status --verbose ==="

    $output = Invoke-ComposeCapture @(
        "run",
        "--rm",
        "liquibase",
        "status",
        "--verbose"
    )

    Add-Evidence $output

    # ----------------------------------------------------------------
    # 14. Validate the changelog again after re-application
    # ----------------------------------------------------------------

    Write-Host ""
    Write-Host "=== 14. liquibase validate final ==="

    $output = Invoke-ComposeCapture @(
        "run",
        "--rm",
        "liquibase",
        "validate"
    )

    Add-Evidence $output

    Write-Host ""
    Write-Host "============================================="
    Write-Host " OK"
    Write-Host " Todos los changesets:"
    Write-Host "   - fueron aplicados"
    Write-Host "   - fueron revertidos"
    Write-Host "   - fueron reaplicados"
    Write-Host "============================================="

    Cleanup 0
}
catch {
    Write-Host ""
    Write-Host "[ERROR] $($_.Exception.Message)"
    Cleanup 1
}
