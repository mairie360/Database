ALTER TABLE course_ratings DROP CONSTRAINT IF EXISTS chk_course_ratings_comment;
ALTER TABLE course_ratings DROP COLUMN IF EXISTS comment;
