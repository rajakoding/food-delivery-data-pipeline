#!/usr/bin/env bash
set -euo pipefail

echo "=== [PostgreSQL Init 01] Membuat roles dan memisahkan database airflow_db & food_delivery_dwh ==="

psql -v ON_ERROR_STOP=1 \
     --username "${POSTGRES_USER}" \
     --dbname "postgres" \
     -v migrator_user="${POSTGRES_USER}" \
     -v airflow_user="${AIRFLOW_DB_USER}" \
     -v airflow_pwd="${AIRFLOW_DB_PASSWORD}" \
     -v airflow_db="${AIRFLOW_DB_NAME}" \
     -v dwh_db="${DWH_DB_NAME}" \
     -v etl_writer="${ETL_WRITER_USER}" \
     -v etl_pwd="${ETL_WRITER_PASSWORD}" \
     -v api_reader="${API_READER_USER}" \
     -v api_pwd="${API_READER_PASSWORD}" \
     -v grafana_reader="${GRAFANA_READER_USER}" \
     -v grafana_pwd="${GRAFANA_READER_PASSWORD}" <<-EOSQL
    -- 1. Role & Database khusus Airflow Metadata DB (menggunakan safe psql quoting)
    CREATE ROLE :"airflow_user" LOGIN PASSWORD :'airflow_pwd';
    CREATE DATABASE :"airflow_db" OWNER :"airflow_user";
    REVOKE ALL ON DATABASE :"airflow_db" FROM PUBLIC;
    GRANT ALL PRIVILEGES ON DATABASE :"airflow_db" TO :"airflow_user";

    -- 2. Database khusus Data Warehouse dimiliki oleh role migrator/owner (POSTGRES_USER)
    CREATE DATABASE :"dwh_db" OWNER :"migrator_user";
    REVOKE ALL ON DATABASE :"dwh_db" FROM PUBLIC;

    -- 3. Roles Data Warehouse berbasis Least Privilege (DML/Read-Only, tanpa DDL)
    CREATE ROLE :"etl_writer" LOGIN PASSWORD :'etl_pwd';
    CREATE ROLE :"api_reader" LOGIN PASSWORD :'api_pwd';
    CREATE ROLE :"grafana_reader" LOGIN PASSWORD :'grafana_pwd';

    GRANT CONNECT ON DATABASE :"dwh_db" TO :"etl_writer";
    GRANT CONNECT ON DATABASE :"dwh_db" TO :"api_reader";
    GRANT CONNECT ON DATABASE :"dwh_db" TO :"grafana_reader";
EOSQL

echo "=== [PostgreSQL Init 02] Menjalankan DDL schemas & tabel pada ${DWH_DB_NAME} ==="
psql -v ON_ERROR_STOP=1 --username "${POSTGRES_USER}" --dbname "${DWH_DB_NAME}" \
    -f /docker-entrypoint-initdb.d/templates/02_init_schemas_and_tables.sql

echo "=== [PostgreSQL Init 03] Menjalankan serving views & RBAC permissions pada ${DWH_DB_NAME} ==="
psql -v ON_ERROR_STOP=1 --username "${POSTGRES_USER}" --dbname "${DWH_DB_NAME}" \
    -v migrator_user="${POSTGRES_USER}" \
    -v etl_writer="${ETL_WRITER_USER}" \
    -v api_reader="${API_READER_USER}" \
    -v grafana_reader="${GRAFANA_READER_USER}" \
    -f /docker-entrypoint-initdb.d/templates/03_grant_permissions_and_views.sql

echo "=== [PostgreSQL Init] Selesai ==="
