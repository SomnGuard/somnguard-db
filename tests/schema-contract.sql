\set ON_ERROR_STOP on

-- Measured scope: targeted schema contracts, not source-code line coverage.
-- The rollback workflow runs this against a fresh database after migrations.
CREATE TEMP TABLE schema_contract_results (
    contract_name TEXT PRIMARY KEY,
    passed BOOLEAN NOT NULL
);

INSERT INTO schema_contract_results (contract_name, passed)
SELECT contract_name, passed
FROM (VALUES
    ('schema security', EXISTS (SELECT 1 FROM information_schema.schemata WHERE schema_name = 'security')),
    ('schema parameterization', EXISTS (SELECT 1 FROM information_schema.schemata WHERE schema_name = 'parameterization')),
    ('schema device_management', EXISTS (SELECT 1 FROM information_schema.schemata WHERE schema_name = 'device_management')),
    ('schema telemetry_service', EXISTS (SELECT 1 FROM information_schema.schemata WHERE schema_name = 'telemetry_service')),
    ('schema monitoring', EXISTS (SELECT 1 FROM information_schema.schemata WHERE schema_name = 'monitoring')),
    ('schema analytics', EXISTS (SELECT 1 FROM information_schema.schemata WHERE schema_name = 'analytics')),
    ('table security.user', to_regclass('security."user"') IS NOT NULL),
    ('table security.role', to_regclass('security.role') IS NOT NULL),
    ('table security.user_role', to_regclass('security.user_role') IS NOT NULL),
    ('table security.audit_login', to_regclass('security.audit_login') IS NOT NULL),
    ('table parameterization.event_type', to_regclass('parameterization.event_type') IS NOT NULL),
    ('table parameterization.severity', to_regclass('parameterization.severity') IS NOT NULL),
    ('table device_management.device', to_regclass('device_management.device') IS NOT NULL),
    ('table device_management.device_assignment', to_regclass('device_management.device_assignment') IS NOT NULL),
    ('table telemetry_service.event', to_regclass('telemetry_service.event') IS NOT NULL),
    ('table telemetry_service.evidence', to_regclass('telemetry_service.evidence') IS NOT NULL),
    ('table telemetry_service.alert_log', to_regclass('telemetry_service.alert_log') IS NOT NULL),
    ('table monitoring.notification', to_regclass('monitoring.notification') IS NOT NULL),
    ('column security.user.password_hash', EXISTS (SELECT 1 FROM information_schema.columns WHERE table_schema = 'security' AND table_name = 'user' AND column_name = 'password_hash' AND data_type = 'text')),
    ('column device_management.device.api_key_hash', EXISTS (SELECT 1 FROM information_schema.columns WHERE table_schema = 'device_management' AND table_name = 'device' AND column_name = 'api_key_hash')),
    ('column device_management.device.claim_code required', EXISTS (SELECT 1 FROM information_schema.columns WHERE table_schema = 'device_management' AND table_name = 'device' AND column_name = 'claim_code' AND is_nullable = 'NO')),
    ('column telemetry_service.event.metadata jsonb', EXISTS (SELECT 1 FROM information_schema.columns WHERE table_schema = 'telemetry_service' AND table_name = 'event' AND column_name = 'metadata' AND data_type = 'jsonb')),
    ('column telemetry_service.evidence.checksum_sha256', EXISTS (SELECT 1 FROM information_schema.columns WHERE table_schema = 'telemetry_service' AND table_name = 'evidence' AND column_name = 'checksum_sha256')),
    ('constraint unique user email', EXISTS (SELECT 1 FROM pg_constraint WHERE conname = 'uq_user_email' AND contype = 'u')),
    ('constraint unique device serial', EXISTS (SELECT 1 FROM pg_constraint WHERE conname = 'uq_device_serial_number' AND contype = 'u')),
    ('constraint non-empty device serial', EXISTS (SELECT 1 FROM pg_constraint WHERE conname = 'ck_device_serial_not_empty' AND contype = 'c')),
    ('constraint evidence positive size', EXISTS (SELECT 1 FROM pg_constraint WHERE conname = 'ck_evidence_size_positive' AND contype = 'c')),
    ('constraint evidence checksum length', EXISTS (SELECT 1 FROM pg_constraint WHERE conname = 'ck_evidence_checksum_length' AND contype = 'c')),
    ('constraint valid notification channel', EXISTS (SELECT 1 FROM pg_constraint WHERE conname = 'ck_notification_channel_valid' AND contype = 'c')),
    ('foreign key event to device', EXISTS (SELECT 1 FROM pg_constraint WHERE contype = 'f' AND conrelid = to_regclass('telemetry_service.event') AND confrelid = to_regclass('device_management.device'))),
    ('foreign key evidence to event', EXISTS (SELECT 1 FROM pg_constraint WHERE contype = 'f' AND conrelid = to_regclass('telemetry_service.evidence') AND confrelid = to_regclass('telemetry_service.event'))),
    ('foreign key notification to user', EXISTS (SELECT 1 FROM pg_constraint WHERE contype = 'f' AND conrelid = to_regclass('monitoring.notification') AND confrelid = to_regclass('security."user"'))),
    ('materialized view analytics event timeline', EXISTS (SELECT 1 FROM pg_matviews WHERE schemaname = 'analytics' AND matviewname = 'v_event_timeline')),
    ('materialized view analytics daily metrics', EXISTS (SELECT 1 FROM pg_matviews WHERE schemaname = 'analytics' AND matviewname = 'v_metrics_daily')),
    ('index event device/time', EXISTS (SELECT 1 FROM pg_indexes WHERE schemaname = 'telemetry_service' AND indexname = 'idx_event_device_time')),
    ('index evidence event', EXISTS (SELECT 1 FROM pg_indexes WHERE schemaname = 'telemetry_service' AND indexname = 'idx_evidence_event_id')),
    ('index device serial', EXISTS (SELECT 1 FROM pg_indexes WHERE schemaname = 'device_management' AND indexname = 'idx_device_serial_active')),
    ('index notification user/time', EXISTS (SELECT 1 FROM pg_indexes WHERE schemaname = 'monitoring' AND indexname = 'idx_notification_user_time'))
) AS expected(contract_name, passed);

DO $$
DECLARE
    total_count INTEGER;
    passed_count INTEGER;
    failed_names TEXT;
    observed_constraint TEXT;
BEGIN
    SELECT COUNT(*), COUNT(*) FILTER (WHERE passed)
      INTO total_count, passed_count
      FROM schema_contract_results;

    SELECT string_agg(contract_name, ', ' ORDER BY contract_name)
      INTO failed_names
      FROM schema_contract_results
      WHERE NOT passed;

    RAISE NOTICE 'SCHEMA_CONTRACT_COVERAGE=%/% (% percent)',
        passed_count, total_count, ROUND(100.0 * passed_count / NULLIF(total_count, 0), 2);

    IF passed_count <> total_count THEN
        RAISE EXCEPTION 'Schema contract checks failed: %', failed_names;
    END IF;

    -- Behavioral check: PostgreSQL must reject an empty device serial using
    -- the intended check constraint. No test row survives this script.
    BEGIN
        INSERT INTO device_management.device (id, serial_number, api_key_hash, claim_code)
        VALUES (gen_random_uuid(), '', 'schema-contract-test-hash', SUBSTRING(MD5(gen_random_uuid()::TEXT) FROM 1 FOR 16));
        RAISE EXCEPTION 'Expected ck_device_serial_not_empty to reject an empty serial';
    EXCEPTION WHEN check_violation THEN
        GET STACKED DIAGNOSTICS observed_constraint = CONSTRAINT_NAME;
        IF observed_constraint <> 'ck_device_serial_not_empty' THEN
            RAISE EXCEPTION 'Unexpected constraint rejected the invalid serial: %', observed_constraint;
        END IF;
    END;
END;
$$;

SELECT 'SCHEMA_CONTRACT_BEHAVIOR=empty device serial rejected by ck_device_serial_not_empty' AS result;
