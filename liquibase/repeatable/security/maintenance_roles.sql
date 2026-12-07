-- Login roles of the platform's maintenance components, so that none of them needs the
-- postgres superuser (Devops/Deploiment):
--
--   metrics_exporter  the Postgres exporter of the observability chart: member of pg_monitor
--                     (statistics views and settings), nothing else, no table of the schema.
--   retention_job     the retention CronJob: sets retention_policies.retention_period, then
--                     calls fn_apply_retention_policies() (SECURITY DEFINER, which purges as
--                     its owner). It cannot read nor change any other table.
--
-- Passwords are changelog parameters like the API roles (security/api_roles.sql): the
-- migration job passes -D<role>_password; without one the role is created NOLOGIN, and an
-- existing role keeps its password. Runs on every update, after api_grants.sql (which only
-- touches the API roles), so rotating a password and re-running the migration applies it.
--
-- Each placeholder sits on its own line inside the $pwd$ quote on purpose (see api_roles.sql).
DO $$
DECLARE
    v_role     RECORD;
    v_password TEXT;
    v_unset    BOOLEAN;
BEGIN
    FOR v_role IN
        SELECT * FROM (VALUES
            ('metrics_exporter', $pwd$
                ${metrics_exporter_password}
            $pwd$),
            ('retention_job',    $pwd$
                ${retention_job_password}
            $pwd$)
        ) AS r(name, password)
    LOOP
        v_password := btrim(v_role.password, E' \t\r\n');
        -- Built by concatenation so Liquibase does not substitute it.
        v_unset := v_password IS NULL
            OR v_password = ''
            OR left(v_password, 2) = '$' || '{';

        IF NOT EXISTS (SELECT 1 FROM pg_roles WHERE rolname = v_role.name) THEN
            EXECUTE format('CREATE ROLE %I NOLOGIN', v_role.name);
        END IF;

        -- INHERIT: metrics_exporter uses the privileges of pg_monitor without SET ROLE.
        EXECUTE format(
            'ALTER ROLE %I NOSUPERUSER NOCREATEDB NOCREATEROLE INHERIT NOREPLICATION NOBYPASSRLS',
            v_role.name
        );

        IF v_unset THEN
            RAISE NOTICE 'No password parameter for role %, password left unchanged.', v_role.name;
        ELSE
            EXECUTE format('ALTER ROLE %I LOGIN PASSWORD %L', v_role.name, v_password);
        END IF;

        -- Start from nothing on every run: a grant removed from this file must not survive.
        EXECUTE format('REVOKE ALL ON ALL TABLES IN SCHEMA public FROM %I', v_role.name);
        EXECUTE format('REVOKE ALL ON ALL SEQUENCES IN SCHEMA public FROM %I', v_role.name);
        EXECUTE format('REVOKE ALL ON ALL FUNCTIONS IN SCHEMA public FROM %I', v_role.name);
        EXECUTE format('REVOKE CREATE ON SCHEMA public FROM %I', v_role.name);
    END LOOP;

    EXECUTE format('GRANT CONNECT ON DATABASE %I TO metrics_exporter, retention_job', current_database());
END;
$$;

GRANT pg_monitor TO metrics_exporter;

GRANT USAGE ON SCHEMA public TO retention_job;
GRANT SELECT (table_name, retention_period), UPDATE (retention_period) ON retention_policies TO retention_job;
GRANT EXECUTE ON FUNCTION fn_apply_retention_policies() TO retention_job;
