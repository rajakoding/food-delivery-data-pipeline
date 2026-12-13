FROM python:3.11-slim-bookworm

ENV PYTHONDONTWRITEBYTECODE=1 \
    PYTHONUNBUFFERED=1

RUN groupadd -g 1000 genuser \
    && useradd -u 1000 -g 1000 -m -s /bin/bash genuser \
    && mkdir -p /app /opt/shared_alerts/manifests \
    && chown -R 1000:1000 /app /opt/shared_alerts

WORKDIR /app

COPY docker/generator/requirements.txt /tmp/requirements.txt
RUN pip install --no-cache-dir -r /tmp/requirements.txt

COPY --chown=1000:1000 generator/ /app/generator/

USER 1000:1000

ENTRYPOINT ["python", "-m", "generator.producer"]
CMD ["--mode", "phase2-stub"]
