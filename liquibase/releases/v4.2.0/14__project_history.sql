-- History of the closure of a project (MAIR-1501). Expand only.
--
-- One row each time a project is closed (`completed`) or reopened (any other status): `projects`
-- only holds the current `status`, nothing else said when or by whom it changed. The business API
-- writes the row in the transaction of the status change (it knows the author, which a trigger on
-- `projects` cannot), and the activity feed of the project reads it next to the comments and the
-- history of the tasks.
--
--   action       `closed` (the status became `completed`) or `reopened` (it left `completed`).
--   changed_by   the agent who did it; like project_comments.author_id the row stays when that agent
--                is erased (anonymize_user() keeps the reference to the anonymized account), NULL
--                after a hard delete of the user.
--   old_status / new_status   the statuses around the change.
--
-- The rows go with their project.
CREATE TABLE IF NOT EXISTS project_history (
    id BIGINT GENERATED ALWAYS AS IDENTITY PRIMARY KEY,
    project_id INT NOT NULL REFERENCES projects (id) ON DELETE CASCADE,
    action TEXT NOT NULL,
    changed_by INT REFERENCES users (id) ON DELETE SET NULL,
    old_status project_status,
    new_status project_status,
    changed_at TIMESTAMPTZ NOT NULL DEFAULT now(),
    CONSTRAINT chk_project_history_action CHECK (action IN ('closed', 'reopened'))
);

-- Newest first, paginated per project (also covers the project foreign key).
CREATE INDEX IF NOT EXISTS idx_project_history_project_changed
    ON project_history (project_id, changed_at DESC, id DESC);
-- Every foreign key has an index (tests/30 lint): export and erasure look the author up.
CREATE INDEX IF NOT EXISTS idx_project_history_changed_by ON project_history (changed_by);
