-- UniFi OS Server (UOS) roles and databases for an external PostgreSQL 14.
--
-- Applied by postgres/init.sh on the first start of the postgres container, or
-- by hand after replacing every $PGPASSWORD occurrence with the password the
-- UniFi OS Server container is configured with:
--
--   psql -v ON_ERROR_STOP=1 -U postgres -d postgres -f init.sql
--
-- The script is idempotent: existing roles get their password and attributes
-- refreshed, existing databases keep their data, and the owner of every
-- database is re-synced to the role listed below.
--
-- PostgreSQL 14 is the target, not a preference: the `ulp-go` service builds SQL
-- with a query parameter glued to the following keyword (`$1AND`), which
-- PostgreSQL 15 and newer reject, and 15 also stopped granting CREATE on schema
-- public to PUBLIC.  UniFi Network itself does not need 14 -- see
-- docs/adr/0003-postgresql-versions.md for the empirical matrix.

\set ON_ERROR_STOP on

-- All UniFi OS roles log in with the same shared password. CREATEDB is needed
-- by the services that create scratch databases while migrating.
DO $$
DECLARE
  role_name text;
BEGIN
  FOREACH role_name IN ARRAY ARRAY[
    'unifi-core',
    'ulp-go',
    'uid',
    'unifi-credential-server',
    'unifi-directory',
    'ucs-agent',
    'ucs-update',
    'unifi-identity-update',
    'unifi-network'
  ]
  LOOP
    IF EXISTS (SELECT 1 FROM pg_roles WHERE rolname = role_name) THEN
      EXECUTE format('ALTER ROLE %I LOGIN CREATEDB PASSWORD %L', role_name, '$PGPASSWORD');
    ELSE
      EXECUTE format('CREATE ROLE %I LOGIN CREATEDB PASSWORD %L', role_name, '$PGPASSWORD');
    END IF;
  END LOOP;
END
$$;

-- Database -> owning role. Every service owns its database; ucs-user-assets is
-- owned by unifi-credential-server and unifi-identity-update by ucs-update.
-- The table is explicitly session-local (pg_temp) so it can never touch a
-- table of the same name in a real schema.
--
-- ulp-go-syslog is the one database UniFi OS would create by itself: ulp-go's
-- start-up script runs `sudo -u postgres createdb ulp-go-syslog`, so the
-- database belongs to the postgres superuser rather than to the service. It
-- exists here so the script finds it and skips that call - the service then
-- owns its database, which is what gives it CREATE on the public schema on
-- PostgreSQL 15 and newer (the database owner may create there, PUBLIC may
-- not). patch.sh additionally adds a schema grant to the script's psql_grant()
-- for the databases it does create itself, e.g. after a console restore.
DROP TABLE IF EXISTS pg_temp.uos_init_databases;
CREATE TEMP TABLE pg_temp.uos_init_databases (db text NOT NULL, owner_role text NOT NULL);
INSERT INTO pg_temp.uos_init_databases (db, owner_role) VALUES
  ('unifi-core',              'unifi-core'),
  ('ulp-go',                  'ulp-go'),
  ('ulp-go-syslog',           'ulp-go'),
  ('uid',                     'uid'),
  ('unifi-credential-server', 'unifi-credential-server'),
  ('ucs-user-assets',         'unifi-credential-server'),
  ('unifi-directory',         'unifi-directory'),
  ('ucs-agent',               'ucs-agent'),
  ('unifi-identity-update',   'ucs-update'),
  ('unifi-network',           'unifi-network');

-- CREATE DATABASE cannot run inside a transaction block, \gexec executes one
-- statement per missing database.
SELECT format('CREATE DATABASE %I OWNER %I', db, owner_role)
  FROM pg_temp.uos_init_databases
 WHERE NOT EXISTS (SELECT 1 FROM pg_database WHERE datname = pg_temp.uos_init_databases.db)
\gexec

-- Keep ownership in sync if the databases already existed.
SELECT format('ALTER DATABASE %I OWNER TO %I', db, owner_role)
  FROM pg_temp.uos_init_databases
\gexec

DROP TABLE pg_temp.uos_init_databases;
