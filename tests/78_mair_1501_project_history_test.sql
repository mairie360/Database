BEGIN;
SELECT plan(15);

-- History of the closure of a project (releases/v4.2.0/14, MAIR-1501): one row per closure or
-- reopening, written by the business API in the transaction of the change, read by the activity feed.

CREATE FUNCTION pg_temp.run_as(p_role TEXT, p_sql TEXT) RETURNS TEXT AS $$
DECLARE
    v_result TEXT := 'ok';
BEGIN
    EXECUTE format('SET LOCAL ROLE %I', p_role);
    BEGIN
        EXECUTE p_sql;
    EXCEPTION WHEN OTHERS THEN
        v_result := SQLSTATE;
    END;
    RESET ROLE;
    RETURN v_result;
END;
$$ LANGUAGE plpgsql;

INSERT INTO users (id, first_name, last_name, email, password)
VALUES (15010, 'Camille', 'Closer', 'camille.closer@mair1501.test', '$argon2id$v=19$m=16,t=2,p=1$dGVzdHNhbHQ$dGVzdGhhc2g'),
       (15011, 'Adam', 'Admin', 'adam.admin@mair1501.test', '$argon2id$v=19$m=16,t=2,p=1$dGVzdHNhbHQ$dGVzdGhhc2g');
SET CONSTRAINTS ALL IMMEDIATE;
INSERT INTO user_roles (user_id, role_id) SELECT 15011, id FROM roles WHERE name = 'Admin';
INSERT INTO projects (id, title, owner_id) VALUES (15010, 'Town hall roof', 15011), (15011, 'Library', 15011);

--- 1. STRUCTURE (4 tests)
SELECT has_table('project_history');
SELECT col_type_is('project_history', 'changed_at', 'timestamp with time zone', 'MAIR-1501 the date keeps its time zone');
SELECT has_index('project_history', 'idx_project_history_project_changed', 'MAIR-1501 the history of a project is indexed');
SELECT col_is_fk('project_history', 'changed_by', 'MAIR-1501 the author is a user');

--- 2. WHAT THE API MAY DO (5 tests)
SELECT is(
    pg_temp.run_as('mairie360_api',
        $$INSERT INTO project_history (project_id, action, changed_by, old_status, new_status)
          VALUES (15010, 'closed', 15010, 'active', 'completed')$$),
    'ok', 'MAIR-1501 mairie360_api records a closure');
SELECT is(
    pg_temp.run_as('mairie360_api',
        $$INSERT INTO project_history (project_id, action, changed_by, old_status, new_status)
          VALUES (15010, 'reopened', 15010, 'completed', 'active')$$),
    'ok', 'MAIR-1501 mairie360_api records a reopening');
SELECT is(pg_temp.run_as('mairie360_api', $$SELECT count(*) FROM project_history$$),
    'ok', 'MAIR-1501 mairie360_api reads the history');
SELECT is(pg_temp.run_as('mairie360_api', $$UPDATE project_history SET changed_by = NULL$$),
    '42501', 'MAIR-1501 the history is never edited');
SELECT is(pg_temp.run_as('mairie360_api', $$DELETE FROM project_history$$),
    '42501', 'MAIR-1501 the history is never deleted by the API');

--- 3. WHAT THE TABLE REFUSES (1 test)
SELECT throws_ok(
    $$INSERT INTO project_history (project_id, action, changed_by) VALUES (15010, 'archived', 15010)$$,
    '23514', NULL, 'MAIR-1501 an unknown action is refused');

--- 4. EXPORT, ERASURE AND PROJECT DELETION (5 tests)
SELECT is(
    jsonb_array_length(export_user_data(15010) -> 'data' -> 'project_history.changed_by'),
    2, 'MAIR-1501 the export lists the closures and reopenings the agent made');
SELECT lives_ok($$SELECT anonymize_user(15010)$$, 'MAIR-1501 the author is erased');
SELECT results_eq(
    $$SELECT action, changed_by FROM project_history WHERE project_id = 15010 ORDER BY id$$,
    $$VALUES ('closed'::TEXT, 15010), ('reopened'::TEXT, 15010)$$,
    'MAIR-1501 the rows stay, pointing to the anonymized account');
INSERT INTO project_history (project_id, action) VALUES (15011, 'closed');
DELETE FROM projects WHERE id = 15011;
SELECT is((SELECT count(*)::INT FROM project_history WHERE project_id = 15011), 0,
          'MAIR-1501 deleting the project removes its history');
SELECT is((SELECT count(*)::INT FROM project_history WHERE project_id = 15010), 2,
          'MAIR-1501 the history of the other project is untouched');

SELECT * FROM finish();
ROLLBACK;
