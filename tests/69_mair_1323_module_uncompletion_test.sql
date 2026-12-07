BEGIN;
SELECT plan(7);

-- A learner un-completes a module ticked by mistake (MAIR-1323): fn_update_user_course_progress
-- recomputes the enrolment on the update, a completed course goes back in progress and loses its
-- completion date, the other modules stay as they are, and completing the module again completes
-- the course again.

INSERT INTO users (id, first_name, last_name, email, password) VALUES
    (13230, 'Una', 'Untick', 'una.untick@mair-1323.test', '$argon2id$v=19$m=16,t=2,p=1$dGVzdHNhbHQ$dGVzdGhhc2g');
INSERT INTO courses (id, title) VALUES (13230, 'Course ticked by mistake');
INSERT INTO course_modules (id, course_id, title, sort_order) VALUES
    (13230, 13230, 'First', 1), (13231, 13230, 'Second', 2);

INSERT INTO user_modules (user_id, module_id, is_completed, completed_at) VALUES
    (13230, 13230, TRUE, CURRENT_TIMESTAMP), (13230, 13231, TRUE, CURRENT_TIMESTAMP);
SELECT is((SELECT status::TEXT || ':' || (completed_at IS NOT NULL)::TEXT
           FROM user_courses WHERE user_id = 13230 AND course_id = 13230),
          'completed:true', 'every module completed: the course is completed');

-- Test 2-4: un-completing the FIRST module only (later modules stay completed).
SELECT lives_ok(
    $$UPDATE user_modules SET is_completed = FALSE, completed_at = NULL
      WHERE user_id = 13230 AND module_id = 13230$$,
    'a completed module can be un-completed'
);
SELECT is((SELECT status::TEXT || ':' || (completed_at IS NULL)::TEXT
           FROM user_courses WHERE user_id = 13230 AND course_id = 13230),
          'in_progress:true', 'the course goes back in progress and loses its completion date');
SELECT is((SELECT is_completed FROM user_modules WHERE user_id = 13230 AND module_id = 13231),
          TRUE, 'the later module stays completed');

-- Test 5: started_at is kept (the agent did start the course).
SELECT isnt((SELECT started_at FROM user_courses WHERE user_id = 13230 AND course_id = 13230),
            NULL, 'the start date is kept');

-- Test 6: completing the module again completes the course again.
UPDATE user_modules SET is_completed = TRUE, completed_at = CURRENT_TIMESTAMP
WHERE user_id = 13230 AND module_id = 13230;
SELECT is((SELECT status::TEXT || ':' || (completed_at IS NOT NULL)::TEXT
           FROM user_courses WHERE user_id = 13230 AND course_id = 13230),
          'completed:true', 'completing it again completes the course again');

-- Test 7: an in-progress course that loses a completed module stays in progress (not reset).
UPDATE user_modules SET is_completed = FALSE, completed_at = NULL
WHERE user_id = 13230 AND module_id = 13231;
UPDATE user_modules SET is_completed = FALSE, completed_at = NULL
WHERE user_id = 13230 AND module_id = 13230;
SELECT is((SELECT status FROM user_courses WHERE user_id = 13230 AND course_id = 13230),
          'in_progress'::progress_status, 'with no module completed the course stays in progress');

SELECT * FROM finish();
ROLLBACK;
