FROM apache/airflow:2.10.2-python3.11

USER root

# Pasang OpenJDK 17 JRE dan utilitas diagnostik (memerlukan internet saat docker build)
RUN apt-get update && apt-get install -y --no-install-recommends \
    openjdk-17-jre-headless \
    curl \
    procps \
    && apt-get clean \
    && rm -rf /var/lib/apt/lists/*

ENV JAVA_HOME=/usr/lib/jvm/java-17-openjdk-amd64
ENV SPARK_HOME=/home/airflow/.local/lib/python3.11/site-packages/pyspark
ENV PATH="/home/airflow/.local/bin:${JAVA_HOME}/bin:${PATH}"

# Siapkan direktori target Python user-site, S3A buffer, staging committer, checkpoint, dan shared alerts
# Menggunakan ownership 1000:0 dan mode 775 agar writable baik untuk UID 1000 maupun arbitrary UID di GID 0
RUN mkdir -p /home/airflow/.local \
             /tmp/spark-s3a-buffer \
             /tmp/spark-s3a-staging \
             /opt/spark/checkpoints \
             /opt/shared_alerts/manifests \
             /opt/spark/work-dir/tests \
    && chown -R 1000:0 /home/airflow/.local \
                       /tmp/spark-s3a-buffer \
                       /tmp/spark-s3a-staging \
                       /opt/spark/checkpoints \
                       /opt/shared_alerts \
                       /opt/spark/work-dir \
    && chmod -R 775 /home/airflow/.local \
                    /tmp/spark-s3a-buffer \
                    /tmp/spark-s3a-staging \
                    /opt/spark/checkpoints \
                    /opt/shared_alerts \
                    /opt/spark/work-dir

COPY --chown=1000:0 scripts/airflow_entrypoint.sh /usr/local/bin/airflow_entrypoint.sh
RUN chmod 755 /usr/local/bin/airflow_entrypoint.sh

USER 1000:0

COPY --chown=1000:0 docker/spark-airflow/requirements.txt /tmp/requirements.txt
RUN id \
    && test -w /home/airflow/.local \
    && pip install --no-cache-dir "apache-airflow==2.10.2" -r /tmp/requirements.txt \
    && test -d "${SPARK_HOME}/jars" \
    && test -w "${SPARK_HOME}/jars"

# Salin 8 JAR terverifikasi ke classpath Spark, validasi SHA-256, dan uji import saat build
COPY --chown=1000:0 docker/spark-airflow/jars/ /tmp/spark-jars/
RUN cd /tmp/spark-jars \
    && sha256sum -c jars.sha256 \
    && cp *.jar "${SPARK_HOME}/jars/" \
    && rm -rf /tmp/spark-jars \
    && cd / \
    && python3 -c "import pyspark, airflow, boto3, psycopg2; print('Spark-Airflow Python dependencies OK')"

WORKDIR /opt/spark/work-dir
