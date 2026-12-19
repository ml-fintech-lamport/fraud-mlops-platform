-- 04-mlflow.sql: dedicated database and role for the shared MLflow tracking server.
-- Idempotent: safe to run at first start (initdb) or by hand on an existing volume.
-- The password is read from the MLFLOW_DB_PASSWORD environment variable of the postgres pod.
\set ON_ERROR_STOP on
\getenv mlflow_password MLFLOW_DB_PASSWORD

SELECT format('CREATE ROLE mlflow LOGIN PASSWORD %L', :'mlflow_password')
WHERE NOT EXISTS (SELECT FROM pg_roles WHERE rolname = 'mlflow') \gexec

SELECT format('ALTER ROLE mlflow PASSWORD %L', :'mlflow_password') \gexec

SELECT 'CREATE DATABASE mlflow OWNER mlflow'
WHERE NOT EXISTS (SELECT FROM pg_database WHERE datname = 'mlflow') \gexec

REVOKE ALL ON DATABASE mlflow FROM PUBLIC;
GRANT CONNECT ON DATABASE mlflow TO mlflow;

-- Read access for the nightly pg_dump role (created by 03-event-services.sql).
SELECT EXISTS (SELECT FROM pg_roles WHERE rolname = 'backup_reader') AS has_backup \gset
\if :has_backup
  GRANT CONNECT ON DATABASE mlflow TO backup_reader;
  \connect mlflow
  GRANT USAGE ON SCHEMA public TO backup_reader;
  GRANT SELECT ON ALL TABLES IN SCHEMA public TO backup_reader;
  GRANT SELECT ON ALL SEQUENCES IN SCHEMA public TO backup_reader;
  ALTER DEFAULT PRIVILEGES FOR ROLE mlflow IN SCHEMA public GRANT SELECT ON TABLES TO backup_reader;
  ALTER DEFAULT PRIVILEGES FOR ROLE mlflow IN SCHEMA public GRANT SELECT ON SEQUENCES TO backup_reader;
\endif
