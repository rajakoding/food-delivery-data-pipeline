-- =============================================================================
-- SERVING VIEWS & RBAC LEAST PRIVILEGE
-- Kontrak Akses:
--   1. migrator_user (POSTGRES_USER): Pemilik database & pelaksana DDL/migrasi.
--   2. etl_writer: Hanya DML (SELECT, INSERT, UPDATE, DELETE) pada silver, gold,
--      dq_audit; TIDAK memiliki hak CREATE/DDL pada schema manapun.
--   3. api_reader & grafana_reader: Read-only SELECT pada seluruh objek analitik
--      di schema gold (dimensi, fakta, realtime_zone_alerts, dan serving views).
--      Akses ke schema silver dan dq_audit (termasuk BYTEA raw_payload_bytes)
--      ditolak sepenuhnya; data audit hanya diakses melalui view terkurasi di gold.
-- =============================================================================

-- View 1: Ringkasan Data Quality Before vs. After (tanpa mengekspos raw payload)
CREATE OR REPLACE VIEW gold.v_dq_audit_summary AS
SELECT
    batch_id,
    attempt_id,
    pipeline_mode,
    total_raw,
    total_valid,
    total_rejected,
    ROUND((total_valid::NUMERIC / NULLIF(total_raw, 0)) * 100, 2) AS valid_pct,
    ROUND((total_rejected::NUMERIC / NULLIF(total_raw, 0)) * 100, 2) AS rejected_pct,
    cnt_missing,
    cnt_invalid_range,
    cnt_invalid_domain,
    cnt_duplicate,
    cnt_invalid_schema,
    execution_time_sec,
    run_timestamp
FROM dq_audit.batch_runs;

-- View 2: Rincian Kategori Anomali & Alasan Penolakan (tanpa BYTEA/raw payload)
CREATE OR REPLACE VIEW gold.v_dq_category_breakdown AS
SELECT
    batch_id,
    anomaly_category,
    rejection_reason,
    COUNT(*) AS rejected_count
FROM dq_audit.rejected_records
GROUP BY batch_id, anomaly_category, rejection_reason;

-- View 3: Pipeline Failure Alerts untuk Grafana & Serving API
CREATE OR REPLACE VIEW gold.v_pipeline_alerts_serving AS
SELECT
    alert_id,
    dag_id,
    task_id,
    run_id,
    severity,
    error_message,
    created_at
FROM dq_audit.pipeline_alerts;

-- View 4: KPI Utama Star Schema (membedakan unique orders vs event count)
CREATE OR REPLACE VIEW gold.v_gold_kpi_summary AS
SELECT
    COUNT(DISTINCT order_id) AS unique_orders,
    COUNT(event_id) AS total_order_events,
    COUNT(DISTINCT order_id) FILTER (WHERE order_status = 'DELIVERED') AS delivered_orders,
    COUNT(DISTINCT order_id) FILTER (WHERE order_status = 'CANCELLED') AS cancelled_orders,
    COALESCE(SUM(subtotal_idr) FILTER (WHERE order_status = 'DELIVERED'), 0) AS delivered_food_subtotal_idr,
    COALESCE(SUM(customer_charge_idr) FILTER (WHERE order_status = 'DELIVERED'), 0) AS delivered_customer_charge_idr
FROM gold.fact_orders;

-- =============================================================================
-- PEMBERIAN HAK AKSES (RBAC)
-- =============================================================================

-- Cabut seluruh hak default dari PUBLIC (termasuk CREATE pada schema public)
REVOKE ALL ON SCHEMA public, silver, gold, dq_audit FROM PUBLIC;

-- 1. etl_writer: DML baca/tulis pada silver, gold, dq_audit (tanpa CREATE/DDL)
GRANT USAGE ON SCHEMA silver, gold, dq_audit TO :"etl_writer";
GRANT SELECT, INSERT, UPDATE, DELETE ON ALL TABLES IN SCHEMA silver, gold, dq_audit TO :"etl_writer";
GRANT USAGE, SELECT ON ALL SEQUENCES IN SCHEMA silver, gold, dq_audit TO :"etl_writer";

-- 2. api_reader: STRICTLY READ-ONLY SELECT pada seluruh tabel & views di schema gold
GRANT USAGE ON SCHEMA gold TO :"api_reader";
GRANT SELECT ON ALL TABLES IN SCHEMA gold TO :"api_reader";

-- 3. grafana_reader: STRICTLY READ-ONLY SELECT pada seluruh tabel & views di schema gold
GRANT USAGE ON SCHEMA gold TO :"grafana_reader";
GRANT SELECT ON ALL TABLES IN SCHEMA gold TO :"grafana_reader";

-- Default privileges untuk objek baru yang dibuat oleh role migrator/owner (POSTGRES_USER)
ALTER DEFAULT PRIVILEGES FOR ROLE :"migrator_user" IN SCHEMA silver, gold, dq_audit
    GRANT SELECT, INSERT, UPDATE, DELETE ON TABLES TO :"etl_writer";
ALTER DEFAULT PRIVILEGES FOR ROLE :"migrator_user" IN SCHEMA silver, gold, dq_audit
    GRANT USAGE, SELECT ON SEQUENCES TO :"etl_writer";
ALTER DEFAULT PRIVILEGES FOR ROLE :"migrator_user" IN SCHEMA gold
    GRANT SELECT ON TABLES TO :"api_reader", :"grafana_reader";
