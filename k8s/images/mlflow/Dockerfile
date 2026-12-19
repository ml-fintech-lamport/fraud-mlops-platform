# MLflow tracking server image (PostgreSQL backend, artifact proxy, basic-auth).
# Versions are pinned: the client used by the ML engineer is mlflow==3.18.0.
FROM python:3.12-slim

ARG MLFLOW_VERSION=3.18.0
ARG PSYCOPG2_VERSION=2.9.13

ENV PYTHONDONTWRITEBYTECODE=1 \
    PYTHONUNBUFFERED=1 \
    PIP_NO_CACHE_DIR=1 \
    PIP_DISABLE_PIP_VERSION_CHECK=1

RUN pip install "mlflow[db,auth]==${MLFLOW_VERSION}" "psycopg2-binary==${PSYCOPG2_VERSION}" \
 && groupadd --gid 10001 appuser \
 && useradd --uid 10001 --gid 10001 --no-create-home --shell /usr/sbin/nologin appuser \
 && mkdir -p /mlartifacts \
 && chown 10001:10001 /mlartifacts

COPY --chmod=0755 entrypoint.sh /usr/local/bin/mlflow-entrypoint.sh

USER 10001:10001
WORKDIR /tmp
EXPOSE 5000
ENTRYPOINT ["/usr/local/bin/mlflow-entrypoint.sh"]
