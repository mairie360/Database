-- MAIR-1433: written review of a formation. The rating a participant gives (course_ratings, one per user
-- and formation) gets an optional comment, written with it. NULL = rating without a comment (every row
-- written until now). Expand only: nullable, bounded like the API validates it.
ALTER TABLE course_ratings ADD COLUMN IF NOT EXISTS comment TEXT;
ALTER TABLE course_ratings ADD CONSTRAINT chk_course_ratings_comment
    CHECK (comment IS NULL OR char_length(btrim(comment)) BETWEEN 1 AND 5000) NOT VALID;
