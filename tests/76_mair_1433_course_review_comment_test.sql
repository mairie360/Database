BEGIN;
SELECT plan(5);

-- MAIR-1433: a rating may carry a written comment (1 to 5000 characters once trimmed), none by default.
SELECT has_column('public', 'course_ratings', 'comment', 'course_ratings has a comment column');
SELECT col_is_null('public', 'course_ratings', 'comment', 'the comment is optional');

INSERT INTO courses (id, title, description) VALUES (990433, 'MAIR-1433', 'review test');
INSERT INTO course_ratings (user_id, course_id, rating) VALUES (1, 990433, 4);
SELECT is((SELECT comment FROM course_ratings WHERE user_id = 1 AND course_id = 990433), NULL,
          'a rating without comment keeps a NULL comment');

SELECT lives_ok($$UPDATE course_ratings SET comment = 'Très utile.' WHERE user_id = 1 AND course_id = 990433$$,
                'a comment is accepted');
SELECT throws_ok($$UPDATE course_ratings SET comment = '   ' WHERE user_id = 1 AND course_id = 990433$$,
                 '23514', NULL, 'a blank comment is refused');

SELECT * FROM finish();
ROLLBACK;
