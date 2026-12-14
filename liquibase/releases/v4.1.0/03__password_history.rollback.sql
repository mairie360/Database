-- The trigger (repeatable/users/trigger_password_history.sql) writes into the table: dropped with
-- it, recreated by the next update of a release that has it.
DROP TRIGGER IF EXISTS tr_users_password_history ON users;
DROP FUNCTION IF EXISTS fn_users_password_history();
DROP TABLE IF EXISTS password_history;
