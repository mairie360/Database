-- Trigram index of the e-learning search on the course description. The search of Mairie360_API
-- (`GET /api/v1/formations/search` and its part of the global search) matches
-- `c.title ILIKE '%term%' OR COALESCE(c.description, '') ILIKE '%term%'`: an OR plans through
-- indexes only when both sides have one, so with `idx_courses_title_trgm` alone every search still
-- read the whole table. The index is on the exact expression the API writes (`description` is
-- nullable): an index on the bare column would not serve it.
CREATE EXTENSION IF NOT EXISTS pg_trgm;

CREATE INDEX IF NOT EXISTS idx_courses_description_trgm
    ON courses USING gin ((COALESCE(description, '')) gin_trgm_ops);
