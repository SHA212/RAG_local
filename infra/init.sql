/* 

Rules initialized at container creation. Executed by database admin/superuser
Alembic MUST connect as admin. ALTER DEFAULT binds to role that runs it
Application MUST connect as user. Admin retains all privileges, subset of which is passed on to user at runtime
All other future users are locked out unless explicitly granted privileges. This script runs only once

*/

-- In case of init failure prevent secrets being stored to logs as plaintext
-- init must be rerun after failure with new volume, after down -v
SET log_statement = 'none';
SET log_min_error_statement = 'panic';

-- Initialize/enable pgvector extension with idempotency for postgresql
CREATE EXTENSION IF NOT EXISTS vector;

-- Pass secret and least privilege user variables from .env through docker-compose
\getenv super POSTGRES_USER --admin
\getenv app_user APP_DB_USER --user
\getenv app_pass APP_DB_PASSWORD
\getenv db_name POSTGRES_DB --target_db

-- Guard against weak passwords or placeholders. Test only app password, admin is created before this runs
SELECT (
    LENGTH(:'app_pass') > 32
    AND :'app_pass' !~ '\s'
    AND position('change_me' IN lower(:'app_pass')) = 0
) AS pass_ok
\gset init_
\if :init_pass_ok
    \echo 'app password accepted'
\else
    DO $$ BEGIN RAISE EXCEPTION 'APP_DB_PASSWORD cannot be smaller than 33 characters, contain whitespace, or use a placeholder'; END $$;
\endif

-- Create runtime user role with idempotency
-- \gexec instead of DO $$ ... $$ since it can take parameters and is secure for passed string literals through %I and %L
-- WHERE NOT EXISTS almost redundant, only for forced manual reruns
SELECT format(
    'CREATE ROLE %I WITH LOGIN PASSWORD %L', :'app_user', :'app_pass'
)
WHERE NOT EXISTS(
    SELECT FROM pg_catalog.pg_roles 
    WHERE rolname = :'app_user'
)
\gexec

-- Lock down DB to all new users and manually allow selected only for user. Admin bypasses all checks
-- Pseudo-role PUBLIC (every role) by default gets CONNECT and TEMPORARY
-- First close all open doors on EVERY database in the cluster (target_db, postgres, template0, template1)
-- Revoking TEMPORARY also removes TEMP rights from user. Re-grant if dbt incremental models need it
SELECT format(
    'REVOKE CONNECT, TEMPORARY ON DATABASE %I FROM PUBLIC', datname
)
FROM pg_catalog.pg_database
\gexec
-- Allow app_user to connect to DB
SELECT format(
    'GRANT CONNECT ON DATABASE %I TO %I', :'db_name', :'app_user'
)
\gexec
-- Deny by default. format() and \gexec retained for style consistency
SELECT format(
    'REVOKE ALL ON SCHEMA public FROM PUBLIC'
)
\gexec
-- Allow user to look up objects in public schema. No row-level rights. Explicit
SELECT format(
    'GRANT USAGE ON SCHEMA public TO %I', :'app_user'
)
\gexec
-- Create Analytics schema that user owns for later dbt views
SELECT format(
    'CREATE SCHEMA IF NOT EXISTS analytics AUTHORIZATION %I', :'app_user'
)
\gexec

-- Later tables created would belong to admin only. So write rules to grant permissions on later tables
-- Allow user to manipulate tables created in public schema by admin
-- DELETE needed in case of re-ingestion/cleanup
SELECT format(
    'ALTER DEFAULT PRIVILEGES FOR ROLE %I IN SCHEMA public GRANT SELECT, INSERT, UPDATE, DELETE ON TABLES TO %I', :'super', :'app_user'
)
\gexec
-- Allow user to use SEQUENCES for SERIAL value columns since INSERT is granted and would fail without it
SELECT format(
    'ALTER DEFAULT PRIVILEGES FOR ROLE %I IN SCHEMA public GRANT USAGE, SELECT ON SEQUENCES TO %I', :'super', :'app_user'
)
\gexec