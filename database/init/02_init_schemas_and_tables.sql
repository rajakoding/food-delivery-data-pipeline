-- =============================================================================
-- DDL DATA WAREHOUSE: food_delivery_dwh
-- Memisahkan schema silver, gold (Star Schema + Real-Time Alerts), dan dq_audit
-- =============================================================================

CREATE SCHEMA IF NOT EXISTS silver;
CREATE SCHEMA IF NOT EXISTS gold;
CREATE SCHEMA IF NOT EXISTS dq_audit;

-- =============================================================================
-- 1. SCHEMA SILVER (Data Transaksi Tervalidasi)
-- =============================================================================
CREATE TABLE IF NOT EXISTS silver.clean_orders (
    event_id          VARCHAR(64) PRIMARY KEY,
    order_id          VARCHAR(64) NOT NULL,
    user_id           VARCHAR(64) NOT NULL,
    restaurant_id     VARCHAR(64) NOT NULL,
    driver_id         VARCHAR(64),
    zone_id           VARCHAR(32) NOT NULL,
    order_status      VARCHAR(20) NOT NULL CHECK (order_status IN ('CREATED', 'DELIVERED', 'CANCELLED')),
    subtotal_idr      NUMERIC(12, 2) NOT NULL CHECK (subtotal_idr >= 0),
    delivery_fee_idr  NUMERIC(12, 2) NOT NULL CHECK (delivery_fee_idr >= 0),
    driver_rating     NUMERIC(3, 2) CHECK (driver_rating IS NULL OR (driver_rating >= 1.0 AND driver_rating <= 5.0)),
    event_timestamp   TIMESTAMPTZ NOT NULL,
    pipeline_mode     VARCHAR(32) NOT NULL,
    batch_id          VARCHAR(64) NOT NULL,
    kafka_topic       VARCHAR(100) NOT NULL,
    kafka_partition   INTEGER NOT NULL,
    kafka_offset      BIGINT NOT NULL,
    processed_at      TIMESTAMPTZ NOT NULL DEFAULT NOW(),
    CONSTRAINT uq_silver_kafka_msg UNIQUE (kafka_topic, kafka_partition, kafka_offset)
);

CREATE INDEX IF NOT EXISTS idx_silver_clean_orders_batch ON silver.clean_orders (batch_id);
CREATE INDEX IF NOT EXISTS idx_silver_clean_orders_order_id ON silver.clean_orders (order_id);
CREATE INDEX IF NOT EXISTS idx_silver_clean_orders_ts ON silver.clean_orders (event_timestamp);

-- =============================================================================
-- 2. SCHEMA DQ_AUDIT (Quarantine Audit Trail, Batch Metrics, Pipeline Alerts)
-- =============================================================================
CREATE TABLE IF NOT EXISTS dq_audit.rejected_records (
    rejection_id       BIGSERIAL PRIMARY KEY,
    audit_record_key   VARCHAR(128) NOT NULL,
    event_id           VARCHAR(64),
    order_id           VARCHAR(64),
    batch_id           VARCHAR(64) NOT NULL,
    attempt_id         VARCHAR(64) NOT NULL,
    anomaly_category   VARCHAR(32) NOT NULL CHECK (
        anomaly_category IN (
            'MISSING_VALUE',
            'INVALID_RANGE',
            'INVALID_DOMAIN',
            'DUPLICATE_RECORD',
            'INVALID_SCHEMA'
        )
    ),
    rejection_reason   TEXT NOT NULL,
    raw_payload_bytes  BYTEA NOT NULL,
    raw_payload_text   TEXT,
    raw_payload_json   JSONB,
    kafka_topic        VARCHAR(100) NOT NULL,
    kafka_partition    INTEGER NOT NULL,
    kafka_offset       BIGINT NOT NULL,
    rejected_at        TIMESTAMPTZ NOT NULL DEFAULT NOW(),
    CONSTRAINT uq_dq_rejected_msg UNIQUE (batch_id, attempt_id, kafka_topic, kafka_partition, kafka_offset)
);

CREATE INDEX IF NOT EXISTS idx_dq_rejected_batch ON dq_audit.rejected_records (batch_id);
CREATE INDEX IF NOT EXISTS idx_dq_rejected_category ON dq_audit.rejected_records (batch_id, anomaly_category);

CREATE TABLE IF NOT EXISTS dq_audit.batch_runs (
    batch_id            VARCHAR(64) PRIMARY KEY,
    attempt_id          VARCHAR(64) NOT NULL,
    pipeline_mode       VARCHAR(32) NOT NULL,
    total_raw           INTEGER NOT NULL,
    total_valid         INTEGER NOT NULL,
    total_rejected      INTEGER NOT NULL,
    cnt_missing         INTEGER NOT NULL DEFAULT 0,
    cnt_invalid_range   INTEGER NOT NULL DEFAULT 0,
    cnt_invalid_domain  INTEGER NOT NULL DEFAULT 0,
    cnt_duplicate       INTEGER NOT NULL DEFAULT 0,
    cnt_invalid_schema  INTEGER NOT NULL DEFAULT 0,
    execution_time_sec  NUMERIC(10, 3) NOT NULL,
    run_timestamp       TIMESTAMPTZ NOT NULL DEFAULT NOW()
);

CREATE TABLE IF NOT EXISTS dq_audit.pipeline_alerts (
    alert_id       BIGSERIAL PRIMARY KEY,
    dag_id         VARCHAR(100) NOT NULL,
    task_id        VARCHAR(100) NOT NULL,
    run_id         VARCHAR(128) NOT NULL,
    severity       VARCHAR(20) NOT NULL DEFAULT 'ERROR',
    error_message  TEXT NOT NULL,
    created_at     TIMESTAMPTZ NOT NULL DEFAULT NOW()
);

-- =============================================================================
-- 3. SCHEMA GOLD (Star Schema Batch + Real-Time Zone Surge Alerts)
-- =============================================================================
CREATE TABLE IF NOT EXISTS gold.dim_restaurants (
    restaurant_sk       SERIAL PRIMARY KEY,
    restaurant_id       VARCHAR(64) NOT NULL UNIQUE,
    restaurant_name     VARCHAR(150) NOT NULL,
    menu_category_id    VARCHAR(32) NOT NULL,
    menu_category_name  VARCHAR(100) NOT NULL,
    avg_prep_time_min   INTEGER NOT NULL,
    city                VARCHAR(80) NOT NULL,
    is_active           BOOLEAN NOT NULL DEFAULT TRUE,
    updated_at          TIMESTAMPTZ NOT NULL DEFAULT NOW()
);

CREATE TABLE IF NOT EXISTS gold.dim_zones (
    zone_sk           SERIAL PRIMARY KEY,
    zone_id           VARCHAR(32) NOT NULL UNIQUE,
    zone_name         VARCHAR(100) NOT NULL,
    district          VARCHAR(100) NOT NULL,
    base_demand_tier  VARCHAR(32) NOT NULL,
    updated_at        TIMESTAMPTZ NOT NULL DEFAULT NOW()
);

CREATE TABLE IF NOT EXISTS gold.dim_drivers (
    driver_sk     SERIAL PRIMARY KEY,
    driver_id     VARCHAR(64) NOT NULL UNIQUE,
    driver_name   VARCHAR(120) NOT NULL,
    vehicle_type  VARCHAR(32) NOT NULL,
    driver_tier   VARCHAR(32) NOT NULL,
    updated_at    TIMESTAMPTZ NOT NULL DEFAULT NOW()
);

-- Entri sentinel deterministik untuk transaksi CREATED/CANCELLED tanpa driver
INSERT INTO gold.dim_drivers (driver_id, driver_name, vehicle_type, driver_tier)
VALUES ('UNKNOWN', 'Unassigned Driver', 'NONE', 'UNASSIGNED')
ON CONFLICT (driver_id) DO NOTHING;

-- Grain: 1 baris merepresentasikan 1 event transaksi valid (event_id)
CREATE TABLE IF NOT EXISTS gold.fact_orders (
    fact_order_sk        BIGSERIAL PRIMARY KEY,
    event_id             VARCHAR(64) NOT NULL UNIQUE,
    order_id             VARCHAR(64) NOT NULL,
    user_id              VARCHAR(64) NOT NULL,
    restaurant_sk        INTEGER NOT NULL REFERENCES gold.dim_restaurants (restaurant_sk),
    zone_sk              INTEGER NOT NULL REFERENCES gold.dim_zones (zone_sk),
    driver_sk            INTEGER NOT NULL REFERENCES gold.dim_drivers (driver_sk),
    order_status         VARCHAR(20) NOT NULL,
    subtotal_idr         NUMERIC(12, 2) NOT NULL,
    delivery_fee_idr     NUMERIC(12, 2) NOT NULL,
    customer_charge_idr  NUMERIC(12, 2) NOT NULL,
    driver_rating        NUMERIC(3, 2),
    event_timestamp      TIMESTAMPTZ NOT NULL,
    order_date           DATE NOT NULL,
    order_hour           SMALLINT NOT NULL,
    batch_id             VARCHAR(64) NOT NULL,
    loaded_at            TIMESTAMPTZ NOT NULL DEFAULT NOW()
);

CREATE INDEX IF NOT EXISTS idx_fact_orders_order_id ON gold.fact_orders (order_id);
CREATE INDEX IF NOT EXISTS idx_fact_orders_date_zone ON gold.fact_orders (order_date, zone_sk);
CREATE INDEX IF NOT EXISTS idx_fact_orders_batch ON gold.fact_orders (batch_id);

-- Tabel agregasi window 1 menit dari Spark Structured Streaming
CREATE TABLE IF NOT EXISTS gold.realtime_zone_alerts (
    window_start                       TIMESTAMPTZ NOT NULL,
    window_end                         TIMESTAMPTZ NOT NULL,
    zone_id                            VARCHAR(32) NOT NULL,
    alert_type                         VARCHAR(32) NOT NULL,
    created_orders                     INTEGER NOT NULL,
    delivered_events                   INTEGER NOT NULL,
    cancelled_events                   INTEGER NOT NULL,
    cancelled_event_share              NUMERIC(5, 4) NOT NULL,
    provisional_delivered_subtotal_idr NUMERIC(14, 2) NOT NULL,
    threshold_value                    NUMERIC(10, 4) NOT NULL,
    severity                           VARCHAR(20) NOT NULL,
    created_at                         TIMESTAMPTZ NOT NULL DEFAULT NOW(),
    PRIMARY KEY (window_start, window_end, zone_id, alert_type)
);
