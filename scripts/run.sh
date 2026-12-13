#!/usr/bin/env bash
# Menjalankan seluruh pipeline. Pemakaian: ./scripts/run.sh [file-bundel-image.tar.gz]
set -euo pipefail
cd "$(dirname "$0")/.."

if [[ $# -gt 0 ]]; then
  echo "== Memuat Docker image dari $1"
  docker load -i "$1"
fi

if [[ ! -f .env ]]; then
  echo "== Membuat .env"
  python3 scripts/create_local_env.py
fi

echo "== Menyalakan service"
docker compose up -d --no-build --pull never

echo "== Menunggu Kafka"
for _ in $(seq 1 60); do
  docker exec kafka /opt/kafka/bin/kafka-topics.sh --bootstrap-server localhost:9092 --list >/dev/null 2>&1 && break
  sleep 5
done

echo "== Membuat topic"
topic="$(grep -E '^KAFKA_TOPIC_ORDERS=' .env | cut -d= -f2- | tr -d "\"'\r")"
docker exec kafka /opt/kafka/bin/kafka-topics.sh --bootstrap-server localhost:9092 \
  --create --if-not-exists --topic "${topic:-orders_stream}" --partitions 1 --replication-factor 1

echo "== Menunggu Airflow"
for _ in $(seq 1 60); do
  docker exec airflow airflow dags list 2>/dev/null | grep -q food_delivery_batch && break
  sleep 5
done
docker exec airflow airflow dags unpause food_delivery_batch

docker compose ps -a
echo "Selesai. Grafana: http://localhost:3000  Airflow: http://localhost:8080"
