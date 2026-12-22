# CLAUDE.md

This file provides guidance to Claude Code (claude.ai/code) when working with code in this repository.

## What this repo is

The PostgreSQL database for the Mairie360 platform, managed entirely as Liquibase
migrations. There is no application code — the deliverable is a schema plus a large
set of PL/pgSQL functions, triggers, and views that push business logic (RBAC/ACL
access control, auditing, soft-deletes, session lifecycle) into the database. It is
consumed by other Mairie360 services (a Rust backend is referenced in comments).

Many existing SQL comments are still in French. Everything new is written in English (comments,
identifiers, PL/pgSQL error messages), and the French text you touch is translated, not extended
(org rule, `../CLAUDE.md` and `../../CLAUDE.md`).

## Commands

```bash
# Run the full test suite (pgTAP via pg_prove). Builds images, exits non-zero on failure.
./test.sh

# Bring up a local dev database with all migrations applied (db on host port 5433)
docker compose up --build

# Tear down local dev db and its volume
docker compose down -v

# Iterate on migrations without rebuilding the db image
docker compose up -d database
docker compose run --rm liquibase --changelog-file=changelog.xml update
```

`./test.sh` also produces a line-coverage report of the PL/pgSQL functions exercised
by the test suite, at `coverage/coverage.lcov` (gitignored). The `database` service
runs with `plpgsql_check` preloaded and `plpgsql_check.profiler=on`
(`docker-compose-test.yml`); after `pg_prove`, `tests/coverage/generate_lcov.py`
queries `plpgsql_profiler_function_tb()` for every plpgsql function in `public`,
maps its body-relative line numbers back to the defining file under
`liquibase/repeatable/` (by locating `CREATE [OR REPLACE] FUNCTION` and the
following `AS $$`), and writes an LCOV file. CI uploads it to Codecov as a separate
`Database-coverage` job in `.github/workflows/cicd.yml` (needs a `CODECOV_TOKEN`
repo secret). Only lines that hold a statement are counted (`plpgsql_check` gives blank and comment lines no
count; MAIR-239). `codecov.yml` makes both Codecov statuses blocking: project coverage at least
90 % (2 % of slack), changed lines at least 80 %. `plpgsql_check` is built from source in `tests/db.Dockerfile` — the
precompiled `postgresql-18-plpgsql-check` apt package is not ABI-compatible with
the official `postgres:18.3-bookworm` image (`undefined symbol: palloc_mul`).

After the unit tests, `test.sh` runs the **upgrade test** (MAIR-413,
`docker-compose-upgrade.yml`, compose project `database-upgrade`): it extracts
the `liquibase/` tree of the release deployed in prod (`UPGRADE_BASELINE`,
default `v1.3.0`, fetched with `git fetch --depth 1` when the tag is missing)
into `.upgrade-baseline/`, migrates an empty database with it, loads
`tests/upgrade/seed.sql`, checks that HEAD refuses to migrate without admin
credentials, applies HEAD twice with credentials (runAlways replay), rolls back
to the previous release tag (so the newest release's `<rollback>`s run) and updates
again, then `pg_prove`s
`tests/upgrade/*_test.sql`. Bump `UPGRADE_BASELINE` together with the prod
`liquibase.image.tag` in Deploiment. The rollback goes back to the git tag
before the newest one, so the whole newest `releases/vX.Y.Z/` folder is undone.

`tests/30_schema_lint_test.sql` (MAIR-476) is a static lint of the migrated
schema: duplicate indexes, non-unique indexes made redundant by a wider one,
unindexed or mistyped foreign keys, tables without primary key, `SECURITY
DEFINER` functions without `search_path`, duplicate triggers. Its `lint_known_*`
temp tables (tolerated findings) are empty since MAIR-477 (`releases/v3.0.0`):
any finding fails the suite. An index only makes another redundant when both use the
same access method (a trigram GIN on `last_name` is not covered by a B-tree starting
with it). `bench/lint.sql` prints the
same rules plus informational ones (`timestamp` without time zone, `int4`
surrogate keys).

**Load test** (`./performance_test.sh` → `bench/run.sh`, MAIR-476): for each data
scale (1, then 2), migrates an empty database (`bench/docker-compose-bench.yml`,
project `database-bench`, `pg_stat_statements` + `auto_explain`), loads
`bench/seed.sql` (scale 1 ≈ 20k users, 2M messages, 2M access_logs, 200k events)
and runs each `bench/scripts/*.sql` with pgbench (`-D scale=N`: the scripts pick
ids across the whole scaled range). Those scripts replay the SQL the APIs send on
their hot paths (copied from the `APIs/*/src/database/` views, plus the
`is_user_active` check API_lib makes on every request): when an API query
changes, update its script. Each script is checked against
`bench/thresholds.conf`, mostly on criteria that do not depend on the machine:
- **blocks**: shared/local/temp blocks touched per transaction at scale 1
  (top-level statements of `pg_stat_statements`). It depends on the plans and the
  data only, so the threshold is strict (about 1.5x the measured value);
- **growth**: blocks per transaction at scale 2 / scale 1, at most 1.3. A query
  that reads about 2x more blocks when the data doubles scans instead of using an
  index and will not hold as the data grows;
- **ms**: average latency at scale 1, a loose safety net (CPU-bound or lock-bound
  regressions) since it depends on the machine.
The seed data is drawn with `setseed()` and pgbench runs with a fixed `--random-seed`
(`bench/run.sh --seed`, 42 by default), so every run draws the same parameters. Each script runs
10 s, unless its first line is `-- bench: transactions=<n>`: a slow script then runs `<n>`
transactions per client, the same sample on any machine (`calendar_range`, 25: with 10 s and
random draws it measured 55 000 to 108 000 blocks per transaction on the same code and its growth
went from 2.8 to 6.1). Keep the duration for fast scripts: a few hundred transactions would
weigh the cold start of each connection (`calendar_event_access` doubled).
`ANALYZE` draws its sample at random, which no seed reaches: the tables a slow script reads get
a statistics target whose sample holds every row at scale 2 (`events`, `event_members`, end of
`bench/seed.sql`), else their plans change from one run to the next (`calendar_range` read 84 800
or 402 000 blocks per transaction at scale 2 on the same draws). A script without a threshold fails. Results go to `bench/results/` (gitignored,
`summary.txt` holds the table). The whole run takes about 11 minutes;
`bench/run.sh --quick` runs scale 1 only (no growth check) to iterate locally.
CICD runs `./performance_test.sh` in `database_cicd.yml` (job `performance_tests`,
on PRs too); `promote-staging.yml` refuses a commit whose main run has a failed
job (MAIR-494), so a breach blocks the promotion to staging but not dev.

There is no way to run a single test file through `test.sh` — it
always runs `pg_prove` over `tests/*.sql`. To run one file, exec into a running
db container: `psql -U postgres -d core -f /path/to/tests/NN_x_test.sql` (each test
file is wrapped in `BEGIN; … ROLLBACK;` so it is self-cleaning).

CI (`.github/workflows/cicd.yml`) delegates everything to the shared
`mairie360/CICD` reusable workflow. A push to `main` only releases dev: the version tag is
computed by semantic-release (**conventionalcommits**, `feat!:` / `BREAKING CHANGE` → major)
and cut by `promote-prod.yml`, see **Promotion to staging and prod** below.

## Migration architecture

`liquibase/changelog.xml` is the root. It `<include>`s one folder per git tag
(semantic-release version) that shipped changesets, then the repeatable changelog:

- `releases/v1.3.0/` — the release deployed in prod; former schema versions
  v1.0.0–v1.2.0 (`01`–`23`);
- `releases/v2.0.0/` — former v1.3.0–v1.8.0 (`01`–`11`);
- `releases/v3.0.0/` — former v1.9.0–v1.12.0 (`01`–`06`);
- `releases/v3.1.0/` — first folder with the MAIR-491 identity (`mair-<n>-NN`,
  `logicalFilePath="releases"`).
- `releases/v3.4.0/` — MAIR-286 (audit log purge), MAIR-289 (erasure), MAIR-498 (compliance service); MAIR-289's `feat` renamed
  the unreleased `releases/v3.3.1` into `releases/v3.4.0` (MAIR-491).
- `releases/v4.0.0/` — first the changesets of the folders `v3.4.1`–`v3.11.1` that never shipped (MAIR-535 event ACL purge,
  MAIR-805 TOTP, MAIR-808 two-factor policy, MAIR-810 passkeys and their manager name, refresh token reuse, groups
  linked to a project, author of a project template): MAIR-812's breaking change turned the next release into v4.0.0,
  so the release folder gate had them regrouped here (files prefixed with their former folder, `v3_5_0__01__…`, ids
  kept, the intermediate `tag-v3.x` dropped). Then MAIR-812 (Keycloak removed, breaking), MAIR-1155 (messaging V2: reactions, system notes,
  mentions of everyone and of groups), then the Projects V2 schema (epic MAIR-822), the Settings V2
  preferences (MAIR-823), the answer of a member to an event invitation (MAIR-1122) and the welcome
  tour state (MAIR-1176).
- `releases/v4.1.0/` — MAIR-1228 (trigram indexes of the global search), MAIR-1231 (`users.job_title`).
- `releases/v4.2.0/` — MAIR-1291 (legacy plaintext passwords cleared), MAIR-1321 (`message_attachments`: files of the
  messages in the object storage of the API, pending until a message of the same conversation names them; pending rows
  of an erased user are deleted by `anonymize_user()`), MAIR-1337 (trigram index of the course description), MAIR-1314
  (`refused` state of `erasure_steps`), MAIR-1316 (`connection_logs` deleted past its period), MAIR-1317
  (`users_audit_log` deleted past its period), MAIR-1415 (`password_history`), MAIR-1477 (backup code index, JIT off), MAIR-1427 (retention of the alerts and the moderation log), MAIR-1393 (`notifications`),
  MAIR-1501 (`project_history`: closure and reopening of a project with author and date, written by the business API in the
  transaction of the status change, read by the activity feed; the author is unknown to a trigger on `projects`),
  MAIR-1467 (identity purged from the older `users_audit_log` rows).

Until MAIR-490 the folders were named after a schema version unrelated to the git
tags. The regrouped changesets keep their id (`rel-1.X.0-NN`) and their former
changelog path as `logicalFilePath`, the identity Liquibase stored in
`databasechangelog` on every instance: never change either, or Liquibase runs them
again. Each folder ends with a `tag-vX.Y.Z` changeset that tags the database with
the git tag; `v1.3.0` and `v2.0.0` were added afterwards, so they carry a
precondition (`onFail="CONTINUE"`, since `MARK_RAN` still writes the tag) that skips
them on a database already past the next tag. Such databases (dev, staging) also
keep the former tags `v1.7.0`–`v1.12.0`.

What each former schema version did, in order:

1. **`rel-1.0.0-*`** (`releases/v1.3.0/01`–`14`) — versioned, run-once changesets.
   Ordered `NN__init_*.sql` files (`01__init_tables` → `14__init_projects`) that
   build the schema module by module: core tables/audit, sessions, roles,
   resources, permissions, rights, groups, access_control, retention policies,
   then the feature modules (calendar, messaging, e-learning, projects).
   All use `splitStatements="false"` because the files contain `DO $$ … $$` blocks
   and function bodies.

2. **`rel-1.1.0-*`** (`releases/v1.3.0/15`–`16`) — the second shipped release
   (FK indexes + missing primary keys).

3. **`rel-1.2.0-*`** (`releases/v1.3.0/17`–`23`) — front-coverage additions
   (profile bio, user prefs/notif settings, calendar & e-learning metadata,
   `task_assignees` multi-assign, `conversations.kind` + message mentions/business
   links, extended enums). Additive only; `tasks.assigned_to` /
   `calendar_event_metadata` retirements are deferred to a later release, and the
   `files` / e-mail modules are out of scope for now. New constraints on
   pre-existing tables are added `NOT VALID` (enforced going forward, no deploy
   failure on legacy data — `VALIDATE CONSTRAINT` is a later ops step).

4. **`rel-1.3.0-*`** (`releases/v2.0.0/01`) — `chk_users_password_hashed`
   (`NOT VALID`, MAIR-169): `users.password` must hold an argon2id PHC hash
   from now on. Existing plaintext rows are grandfathered by the constraint
   and migrated in place by `repeatable/users/migrate_legacy_password.sql`
   (called from the API login path, or a one-off admin script for accounts
   that never reconnect); hashing itself happens outside Postgres (pgcrypto
   has no argon2id), so this repo only stores and validates the hash shape.

5. **`rel-1.4.0-*`** (`releases/v2.0.0/02`–`03`) — SSO identities (MAIR-141), removed by
   `mair-812-01` (see below): `user_identities` and its functions no longer exist. What stays is
   `users.password` made nullable (`chk_users_password_hashed` still applies to non-NULL values):
   an account with no local password sets one through the e-mailed link.

6. **`rel-1.5.0-*`** (`releases/v2.0.0/04`–`05`) — explicit read acknowledgement (MAIR-269):
   `conversation_read_cursors` (`user_id`, `conversation_id`, `last_read_message_id`; kept apart
   from `unread_counters` because those rows are deleted when they reach zero, which would forget
   the cursor), `idx_messages_conversation_id_id` for the recount, and `messages.id` loses its
   column default. The behaviour lives in `repeatable/messages/`: `fn_acknowledge_read()` moves the
   cursor forward only (`GREATEST`), recounts the messages after it written by someone else
   (recipients only: group members of a group conversation, non-excluded members of a direct one)
   and rewrites `unread_counters`; it answers NULL when the message is not in the conversation.
   `fn_before_message_insert()` (`BEFORE INSERT` on `messages`) takes
   `pg_advisory_xact_lock(360, conversation_id)` — the same lock as the acknowledgement, held until
   commit — and only then draws the id (`nextval` when none is given, explicit ids are kept), so
   within a conversation a message committed later always has a higher id and one cursor is enough.
   No backfill: existing counters are left as is and corrected by the first acknowledgement.
   Deploy it before (or with) the Message_API release that calls `fn_acknowledge_read`.

7. **`rel-1.6.0-*`** (`releases/v2.0.0/06`) — validates the constraints left `NOT VALID` by
   v1.2.0/v1.3.0 (MAIR-236). Legacy rows are repaired first with the least destructive fix (dangling
   reference or out-of-range value reset to NULL/default, a file-based attachment without URL is
   re-typed `other`; nothing is deleted), then `VALIDATE CONSTRAINT` runs. `chk_users_password_hashed`
   is validated only when no plaintext password remains, otherwise it stays `NOT VALID` with a
   NOTICE. The retention side lives in `repeatable/retention/`: `fn_ensure_access_logs_partitions()`
   (monthly `access_logs_yYYYYmMM` partitions, moves rows out of the DEFAULT partition, also run at
   deploy) and `fn_apply_retention_policies()` (deletes expired `sessions`, drops expired
   `access_logs` partitions; `COLD_STORAGE` policies are skipped, no target exists yet). Neither is
   executable by PUBLIC/API roles; the platform must schedule the latter (CronJob in Deploiment,
   not part of this repo).

8. **`rel-1.7.0-*`** (`releases/v2.0.0/07`) — `uq_users_email_lower`, unique index on
   `lower(email)` (MAIR-413); the migration stops and lists the accounts when two e-mails
   differ only by case. First changeset with a `<rollback>`: every changeset since has one.
   Older ones have no rollback, going back past it means restoring a dump.

9. **`rel-1.8.0-*`** (`releases/v2.0.0/08`–`11`) — schema side of the 2 October 2026 audit of the
   APIs, one changeset per file, each with a `<rollback>` (`NN__x.rollback.sql`). Deploy it
   before (or with) the API releases that use these columns.
   - `08__event_approval` (MAIR-392): the approval of an event lives on `events` (`approval_status`
     `event_validation_status`, `approval_decided_by` → `users` `ON DELETE SET NULL`,
     `approval_decided_at`; `chk_events_approval_decision`: a pending event carries no decision),
     backfilled from the member statuses (`refused` > `pending` > `validated`).
     `event_members.validation_status` is kept but no longer read by Calendar_API.
     `v_securable_events` (`events.*`) is recreated so it carries the new columns.
   - `09__task_description_comments_history` (MAIR-393): `tasks.description` (`TEXT NOT NULL
     DEFAULT ''`, ≤ 5000 chars) and `tasks.updated_by` (author of the last write, set by Project_API
     on every INSERT/UPDATE; NULL = system write, e.g. `fn_archive_user()`). `task_comments`
     (`task_id`, `author_id`, `message` 1–2000 chars, `created_at`) replaces
     `tasks.custom_fields->'comments'`. `task_history` gains `action` (`task_created` /
     `task_updated` / `status_changed`), `changes` (`{"<field>": {"from", "to"}}`) and `label` (free
     text of migrated legacy entries only), and is written exclusively by
     `repeatable/project/fn_log_task_change.sql` (`SECURITY DEFINER`, `AFTER INSERT OR UPDATE ON
     tasks`, signs with `NEW.updated_by`); project_api only has `SELECT` on it. The legacy
     `custom_fields` `comments` / `history` arrays are moved into the tables and stripped from the
     JSONB (the rollback puts them back).
   - `10__conversation_creator_and_replies` (MAIR-394): `conversations.created_by` (creator,
     `ON DELETE SET NULL`, backfilled with the earliest member): only the creator or an
     administrator may add members or remove someone else. `messages.reply_to_id` (the API's
     `citation`) with a composite foreign key `(conversation_id, reply_to_id) → messages
     (conversation_id, id)` `ON DELETE SET NULL (reply_to_id)`, so a reply always quotes a message
     of the same conversation (`uq_messages_conversation_id_id` backs it).
   - `11__messaging_moderation_log` (MAIR-394): no foreign key, snapshot of the deleted content;
     one row per message of someone else or conversation deleted by an administrator,
     INSERT-only for `message_api`.

10. **`rel-1.9.0-*`** (`releases/v3.0.0/01`–`02`) — one direct conversation per pair of agents
   (MAIR-478), with its `<rollback>`. `conversations.direct_user_low` /
   `direct_user_high` (→ `users` `ON DELETE CASCADE`) hold the two participants of a `direct`
   conversation, lowest id first; `chk_conversations_direct_pair` requires them (and no group) for
   `direct` and forbids them otherwise, `uq_conversations_direct_pair` allows one direct
   conversation per pair. Message_API had written `kind = 'direct'` for every conversation without
   a group: the backfill keeps `direct` only for the conversations without a group titled
   `Direct <id>` (the BFF's) or untitled whose members, title id, creator and message authors make
   exactly two agents, merges the duplicates of a pair into the oldest one (messages, membership,
   unread counters added up, earliest read cursor), gives a participant who had left a hidden row
   back (`is_excluded = TRUE`, how Message_API now hides a direct conversation) and turns everything
   else into `group`. The rollback drops the columns and restores the v1.2.0 `kind` rule; merges and
   hidden rows stay. `02__conversations_resource` declares the `conversations` resource and its
   permissions, and gives the role rights `12__init_messaging.sql` meant to give (they matched nothing,
   so `check_access()` answered `-1` for any conversation); Message_API asks it who may delete a
   conversation. **Deploy it with the Message_API release of MAIR-478**: older Message_API
   versions insert `direct` conversations without a pair, which the constraint now refuses.

11. **`rel-1.10.0-*`** (`releases/v3.0.0/03`) — phone number as country + national number
   (MAIR-480): `users.phone_country` (ISO 3166-1 alpha-2) and `users.phone_number` (national
   significant number, digits only, no trunk prefix: `0612345678` is stored `FR` / `612345678`),
   both set or both NULL (`chk_users_phone`, written with `COALESCE` because a CHECK passes on
   NULL). Legacy French numbers (`0…`, overseas departments by prefix, `33…`) are backfilled; any
   other legacy value keeps the constraint `NOT VALID` with a NOTICE listing the users.
   `create_user()` takes `p_phone_country` as its last parameter. Legacy writers that still send a
   French national number without its country (the mairie360_api_lib test fixtures, an older API
   during a deploy) are converted by `repeatable/users/trigger_normalize_legacy_phone.sql` with the
   backfill rules; any other number without a country is refused (`23514`). The release rollback
   drops that trigger, the next update recreates it.

12. **`rel-1.11.0-*`** (`releases/v3.0.0/04`–`05`) — findings of the schema lint and bench of MAIR-476,
   fixed by MAIR-477, rollback per changeset.
   - `04__drop_redundant_indexes`: drops the five indexes the lint reported as duplicates or
     prefixes of a wider index (`idx_sessions_token_lookup`, `idx_messages_conversation_id_id`,
     `idx_task_history_task_id`, `idx_user_roles_user`, `idx_permissions_resource_id`).
   - `05__users_search_trigram`: `pg_trgm` and GIN trigram indexes on `users.first_name`,
     `last_name`, `email`, `first_name || ' ' || last_name` and `last_name || ' ' || first_name`,
     for the `ILIKE '%term%'` searches of Core_API. The APIs must build full names with `||`:
     `concat_ws` is not IMMUTABLE, cannot be indexed, and one unindexed branch of the `OR` brings
     back the sequential scan. Do not add a B-tree on `(last_name, first_name, id)`: the planner
     then walks it for broad searches (22 ms instead of 1.2 ms on 10 000 users).
   - The duplicate trigger `trg_users_updated_at` is dropped by its repeatable file
     (`repeatable/users/trigger_user_update.sql` now only holds the `DROP TRIGGER IF EXISTS`).
   `tests/33_users_search_trigram_test.sql` checks the indexes and that the API search plan uses
   them; the bench holds `core_directory_search` to the strict thresholds (126 blocks per
   transaction, growth 1.20).

13. **`rel-1.12.0-*`** (`releases/v3.0.0/06`) — event dates bounded to
   `[1970-01-01, 3000-01-01)` UTC (MAIR-481), rollback per changeset.
   `06__events_date_window` deletes the events outside that window, or repeating along a rule
   outside it, with their members, message links and group ACL entries, then the rules outside
   it (fuzzing pollution: Postgres prints years outside 0001–9999 in a form Calendar_API cannot
   parse back, so these rows made `GET /events/{id}` and `GET /calendar` answer 500), and adds
   `chk_events_date_window` and `chk_recurrence_date_window` (a rule's `end_date`, the day after
   its last occurrence, may equal `3000-01-01`; `NULL` = never ends). The rollback only drops the
   constraints. Calendar_API applies the same window and answers 400 first.
   `tests/34_events_date_window_test.sql` covers the constraints, the upgrade test the cleanup.

14. **`mair-477-01`** (`releases/v3.1.0/01`) — B-tree `idx_users_name_order` on
   `users (last_name, first_name, id)`, the order of Core_API's admin user list (MAIR-477, found
   by the MAIR-474 load test): without it each page sorted every user (10 143 blocks per
   transaction at a random page in the bench, 249 now). Core_API only orders by it without a
   search; with one it collects the matches first through the trigram indexes, otherwise the
   generic plan of the prepared query walks this index for a selective search (directory search
   126 → 986 blocks). `tests/35_users_name_order_test.sql` checks the index and the page plan;
   `tests/33` drops it in its transaction to read the trigram plans; the bench holds
   `core_admin_users` (OFFSET pages: growth 1.48 by design) and `core_directory_search`.

15. **`mair-477-02`** (`releases/v3.1.0/02`) — one trigram GIN `idx_users_search_text_trgm` on the
   expression `lower(first_name || ' ' || last_name || chr(31) || last_name || ' ' || first_name
   || chr(31) || email)`, replacing the five trigram indexes of `rel-1.11.0-02`. The searches of
   Core_API matched five `ILIKE` joined by OR: a broad term read the whole table, five `ILIKE` per
   row (14 to 74 ms on 10 000 users, the main load of Core_API's Postgres under the MAIR-474 load
   test); one `LIKE` on this expression takes 0.7 to 3.9 ms, generic plans included. `chr(31)`
   keeps a term from matching across fields. An expression index, not a generated column:
   `v_users_active` / `v_users_archived` select `users.*` and would carry a column the rollback
   could not drop. Core_API must write the exact expression; `tests/33` checks the plan.
16. **`mair-502-01`** (`releases/v3.1.0/03`) — `tasks.archived_at`: a completed task is archived.
   The repeatable trigger `tr_before_task_archive` (`project/fn_set_task_archived_at.sql`) sets it
   when a task becomes `completed` (keeping the first date while it stays completed) and clears it
   when it is reopened; the changeset backfills the completed tasks (`updated_at`). Partial indexes
   `idx_tasks_project_active` (`project_id, created_at, id`, the order of Project_API's lists) and
   `idx_tasks_project_archived` (`project_id, archived_at DESC, id DESC`). Project_API shows the
   active tasks in the project detail and the archived ones in their own list; its counters count
   both. This `feat` renamed the unreleased `releases/v3.0.1` into `releases/v3.1.0` (MAIR-491).
17. **`mair-558-01`** (`releases/v3.1.0/06`) — backfills `projects.priority` (rel-1.2.0, default
   `medium`, written by nobody until then) with the highest priority of each project's tasks, the
   value Project_API showed before it started storing the priority chosen in the creation form
   (MAIR-558). `project_status` already had `todo` and `review` (rel-1.2.0), so no schema change.
   Data only, empty `<rollback/>`; the upgrade test checks it (projects 100 and 101 of its seed).
18. **`mair-564-01`** (`releases/v3.1.0/07`) — one role per user (MAIR-564): `user_roles_pkey`
   becomes `(user_id)`, so a second role is a unique violation (`23505`). Accounts holding several
   roles keep their lowest role id, the one their JWT `role` claim already carried (MAIR-529); the
   dropped rows are listed in a NOTICE and the rollback (former key `(user_id, role_id)`) does not
   bring them back. The repeatable trigger `tr_user_roles_replace_default`
   (`roles/trigger_replace_default_role.sql`, `BEFORE INSERT`) lets a role written after the
   default Guest replace it (registration then grant, the `mairie360_api_lib` fixtures' `ON
   CONFLICT DO NOTHING`); any other second role is refused. Core_API grants with
   `INSERT … ON CONFLICT (user_id) DO UPDATE`, which needs this key: deploy it before (or with)
   the Core_API release of MAIR-564. `tests/38_one_role_per_user_test.sql` and the upgrade test
   cover it.
19. **`mair-566-01`** (`releases/v3.1.0/08`) — task statuses per project, copied from project
   templates. `project_templates` (`is_default`: the template of a project created without one,
   undeletable) and `project_template_statuses`; `project_task_statuses` (name, `#RRGGBB` colour,
   position unique per project and deferred so a reorder can swap, one of the three `task_status`
   categories `todo` / `in_progress` / `completed`); `projects.template_id`; `tasks.status_id`
   (`NOT NULL`, `ON DELETE RESTRICT`: a status holding tasks is deleted after they are moved).
   Seeds the templates Simple (default), Avec validation, Marché public and Événement; existing
   projects get Simple's statuses and every task the first status of its category (`review`
   becomes `in_progress`). The behaviour lives in `repeatable/project/`:
   `fn_apply_task_status` (`tr_before_task_apply_status`, named to fire before
   `tr_before_task_archive`) keeps `tasks.status` equal to the category of `status_id`, refuses a
   status of another project (`23503`), and gives a writer setting the category alone the first
   status of it; `fn_project_templates.sql` sets the default template and copies the template's
   statuses (and custom fields) into a new project; `fn_check_status_categories.sql` keeps one
   status per category in every project and template (deferred constraint triggers, `23514`) and
   moves the tasks of a status whose category changes. `fn_log_task_change` logs a move between
   two statuses of one category too, reading `status_id` through `to_jsonb` so the migrations
   replayed after a rollback still update tasks. `tests/39` and the upgrade test cover it.

20. **`mair-286-01`** (`releases/v3.4.0/01`) — one-off purge of `password` and `photo` from
   `previous_data` / `new_data` of every `users_audit_log` row (MAIR-286): the audit trigger used to
   copy the whole `users` row, plaintext passwords of the pre-MAIR-169 accounts included. The
   append-only guard is disabled for that `UPDATE` only. Irreversible (the rollback is a no-op);
   the record for the mairies is `gdpr/purges.md`. `fn_audit_and_mutate_user()` now leaves those
   columns out, and its changeset runs before the admin seed in `changelog-repeatable.xml`, so the
   update that replaces it does not audit the new admin password with the old function.

21. **`mair-289-01`–`03`** (`releases/v3.4.0/02`–`04`) — erasure of a user (MAIR-289), rollback
   per changeset. `02` turns the `ON DELETE CASCADE` of `conversations.direct_user_low/high` and
   `user_courses.user_id` into `NO ACTION` (a direct conversation stays for the other participant,
   a training record is kept); `03` adds `ANONYMIZE` to `archive_strategy_type` (Postgres cannot
   drop it: the rollback leaves it, unused); `04` adds the `users` policy, `1 year`, `ANONYMIZE`
   (the mairie sets its own period in `retention_policies`, MAIR-294).

22. **`mair-498-01`** (`releases/v3.4.0/05`) — tables of the per-instance compliance service
   (MAIR-498, Compliance_API): `compliance_journal` (append-only, `tr_immutable_compliance_journal`:
   kind, storage, location, action, rows, masked excerpt, cause hint, the erased `user_id` without
   foreign key; never a value) and `erasure_steps` (one row per user and step: keycloak, resend,
   s3, redis, backup_key, database; status, attempts, `last_error` without data; the `keycloak` step was removed by `mair-812-01`). The role
   `compliance_api` (`api_roles.sql`, `-Dcompliance_api_password`) reads no personal table: it
   calls `fn_compliance_scan()` (counts of retention-overdue rows, archived-overdue accounts, rows
   left on anonymized accounts; messages excluded) and `fn_erasure_targets(user_id)` (e-mail,
   read before `anonymize_user()`), both in `repeatable/security/compliance.sql`,
   writes its journal and the steps, and runs `anonymize_user()`. `tests/42_compliance_service_test.sql`.

23. **`mair-805-01`** (`releases/v4.0.0/v3_5_0__01`) — second factor managed by Core (MAIR-805, epic MAIR-804,
   replaces Keycloak's 2FA): `user_totp` (one row per user: TOTP secret sealed by Core with AES-GCM,
   the key `TOTP_ENCRYPTION_KEY` stays outside the database; `confirmed_at` NULL while the enrolment
   is pending; `last_used_step` refuses a replayed code) and `user_backup_codes` (Argon2 hashes of
   the single-use codes, `used_at`). Only `core_api` reads or writes them (`api_grants.sql`).
   `anonymize_user()` deletes both, `fn_compliance_scan()` checks them, `gdpr/inventory.yaml` lists
   them as credentials; tests `tests/44_user_totp_test.sql`, `20_api_roles_test.sql`,
   `41_gdpr_erasure_test.sql`.

24. **`mair-808-01`** (`releases/v4.0.0/v3_6_0__01`) — two-factor policy of the instance (MAIR-808, epic
   MAIR-804): `two_factor_policy`, a single row (`id = 1`, never inserted or deleted) with `required`
   (off at first), the allowed modes `totp_allowed` / `passkey_allowed` (off until MAIR-810) /
   `backup_codes_allowed`, at least one real mode allowed (`chk_two_factor_policy_one_mode`), and
   `updated_by` (no foreign key, like the audit tables: the policy survives a `TRUNCATE users CASCADE` of the
   test tooling; exported through the extra list of `export_user_data`) / `updated_at`. Only `core_api` reads and updates it. A trigger writes every change
   (author, before, after) to `two_factor_policy_audit_log`, append-only and out of reach of the API
   roles. Tests `tests/45_two_factor_policy_test.sql`, `20_api_roles_test.sql`.

25. **`mair-810-01`** (`releases/v4.0.0/v3_7_0__01`) — passkeys (WebAuthn) managed by Core (MAIR-810, epic MAIR-804):
   `user_passkeys` (several per user, `credential_id` unique, `passkey` the serialized credential never returned
   by the API, `label`, `last_used_at`), `ON DELETE CASCADE` and deleted by `anonymize_user()`. Only `core_api`
   has privileges on it. Test `tests/46_user_passkeys_test.sql`.

26b. **`mair-810-02`** (`releases/v4.0.0/v3_10_0__01`) — `user_passkeys.provider`: name of the passkey manager Core deduces from the
   AAGUID at registration (NULL when unknown or for older passkeys, never blank). Test `tests/46_user_passkeys_test.sql`.

26. **`mair-695-01`** (`releases/v4.0.0/v3_8_0__01`) — reuse of a rotated refresh token: `sessions.previous_token_hash`
   (hash of the token the last rotation replaced) and `sessions.rotated_at`, both NULL until the first rotation, with
   the partial index `idx_sessions_previous_token_hash`. Core_API writes them in its rotation `UPDATE` and looks a
   session up by the previous hash to tell a reuse within its grace window (refused) from a later one (session
   revoked). `v_sessions` (`SELECT *`) is not recreated: Core reads these columns from `sessions`. Test
   `tests/47_sessions_refresh_token_reuse_test.sql`.

27. **`mair-683-01`** (`releases/v4.0.0/v3_9_0__01`) — groups linked to a project: `project_groups` (`project_id`,
   `group_id`, `linked_at`; primary key on the pair, `idx_project_groups_group_id`), `ON DELETE CASCADE` on both
   sides. Every current and future member of a linked group sees the project in Project_API, with the rights of a
   project member; Project_API checks the caller may link the group and keeps one group per project. `project_api`
   writes the table and reads `groups (id, name)`. Test `tests/48_project_groups_test.sql`.

28. **`mair-691-01`** (`releases/v4.0.0/v3_11_0__01`) — author of a project template: `project_templates.created_by`
   (indexed; the foreign key it was created with is dropped by `mair-691-02`, see below), backfilled with the system admin (`users.id = 1`) for the existing templates.
   On a new database that account is seeded after the changesets, so `seed_admin_account()` does the same
   backfill once it has created it. Project_API lets an Admin manage every template and a Responsable only
   the ones they created, never the default one; a template without author can only be managed by an Admin.
   Classified in the GDPR inventory (identifier, `anonymize`, visible to administrators only). Deploy it before
   the Project_API release that reads the column. `tests/49_project_template_author_test.sql` and the upgrade test.
29. **`mair-691-02`** (`releases/v4.0.0/v3_11_1__01`) — drops `project_templates_created_by_fkey`. The API test harness
   (`mairie360_api_lib`) starts with `TRUNCATE users … CASCADE`, which a foreign key from `project_templates` to
   `users` extends to the templates and their statuses (no project created in a test then gets statuses). The
   author is only compared with the caller's id and user ids are never reused, so an id left by a hard delete
   matches nobody. Do not add a foreign key from a seeded reference table (templates, roles) to `users`.
30. **`mair-812-01`** (`releases/v4.0.0/01`) — Keycloak removed (MAIR-812, epic MAIR-804): Core is the only account
   system. Drops `user_identities`, `link_user_identity()`, `resolve_user_identity()` and `v_users_sso_export`
   (with their grants and the `fn_erasure_targets` field `keycloak_subject`), deletes the `keycloak` rows of
   `erasure_steps` and removes that step from its `CHECK`. The data of `user_identities` is lost for good (the
   rollback gives the empty table back); `compliance_storage` keeps its `keycloak` value (Postgres cannot drop one,
   and the append-only `compliance_journal` keeps the proof of past erasures). `users.password` stays nullable.
   Breaking: **deploy it after** the Core_API, Compliance_API and API_lib releases that no longer use these objects.
   Test `tests/50_keycloak_removed_test.sql`.
31. **`mair-1155-01`–`03`** (`releases/v4.0.0/02`–`04`) — messaging V2 (MAIR-1155, epic MAIR-821), rollback per
   changeset, expand only. `01` `message_reactions` (`message_id` → `messages`, `user_id` → `users`, both `ON DELETE
   CASCADE`; `emoji` 1–32 characters without whitespace or control character, `chk_message_reactions_emoji`;
   primary key `(message_id, user_id, emoji)`, so Message_API adds a reaction with `ON CONFLICT DO NOTHING`;
   `idx_message_reactions_user_id`). `02` system notes of the membership changes: `messages.kind` (`'user'` by
   default or `'system'`, `chk_messages_kind`) and `messages.system_event` (`{"action": "members_added" |
   "member_removed" | "member_left", "actor_id", "user_ids"}`, set for a note only: `chk_messages_system_event`,
   `chk_messages_system_event_shape`); a note has the actor as `owner_id` and an empty `content`, and counts as unread
   for nobody (`fn_auto_increment_unread_counter` returns early, `fn_acknowledge_read` recounts `kind = 'user'`
   only). The rollback deletes the notes. `03` `messages.mentions_everyone` (`FALSE` by default) and
   `message_group_mentions` (`message_id`, `group_id` → `groups`, both `ON DELETE CASCADE`, primary key on the pair,
   `idx_message_group_mentions_group_id`), next to `message_mentions`. `message_api` gets `SELECT, INSERT, DELETE` on
   both new tables and reads `groups (id, name)` (group mention suggestions); `anonymize_user()` deletes the reactions
   of the erased user and `fn_compliance_scan()` checks them. Test `tests/51_messaging_v2_test.sql`.
32. **`mair-1085-01`** (`releases/v4.0.0/05`) — budget of a project (MAIR-1085, epic MAIR-822 Projects V2):
   `projects.budget_voted` and `projects.budget_committed`, `BIGINT` amounts in cents, NULL until filled in,
   `chk_projects_budget_voted` / `chk_projects_budget_committed` (`>= 0`). Not personal. Test `tests/52_project_budget_test.sql`.
33. **`mair-1086-01`** (`releases/v4.0.0/06`) — milestones of a project (MAIR-1086): `project_milestones` (`project_id`
   `ON DELETE CASCADE`, `title` 1–255 characters once trimmed, `due_date DATE`, `reached`, `created_by` / `updated_by`,
   `created_at` / `updated_at` `TIMESTAMPTZ`, `deleted_at` = soft delete), partial index
   `idx_project_milestones_project_due (project_id, due_date, id) WHERE deleted_at IS NULL`. The authors are not foreign
   keys (same reason as `mair-691-02`) and are exported through the extra list of `export_user_data`; `updated_at` is
   refreshed by `repeatable/project/trg_project_milestones_updated_at.sql`. `project_api` writes it. Test
   `tests/53_project_milestones_test.sql`.
34. **`mair-1087-01`** (`releases/v4.0.0/07`) — start date of a task (MAIR-1087): `tasks.start_date`, `TIMESTAMP` like
   `tasks.due_date`, NULL when not planned, `chk_tasks_start_before_due` (`start_date <= due_date` when both are set).
   `fn_log_task_change` writes a change of it to `task_history` (`changes.start_date`, read through `to_jsonb` like
   `status_id`). Test `tests/54_task_start_date_test.sql`.
35. **`mair-1088-01`** (`releases/v4.0.0/08`) — role of a member in a project (MAIR-1088): enum `project_member_role`
   (`manager`, `contributor`, `reader`) and `project_members.role NOT NULL DEFAULT 'contributor'`, so the members added
   before and the Project_API release in prod (which does not send it) are contributors. Project_API decides what each
   role may do. Test `tests/55_project_member_roles_test.sql`.
36. **`mair-1089-01`** (`releases/v4.0.0/09`) — comments of a project (MAIR-1089): `project_comments` (`project_id`
   `ON DELETE CASCADE`, `author_id` → `users` `ON DELETE SET NULL`, `message` 1–2000 characters, `created_at TIMESTAMPTZ`),
   index `(project_id, created_at DESC, id DESC)` plus the author index. Treated like `task_comments`: exported through
   its foreign key by `export_user_data`, kept by `anonymize_user()` (the author becomes the anonymized account).
   `project_api` writes it. Test `tests/56_project_comments_test.sql`.
37. **`mair-823-01`** (`releases/v4.0.0/10`) — Settings V2 (MAIR-823): `user_preferences.autosave` (drafts saved every
   30 seconds), `user_notification_settings.system_updates` (notification type) and `user_notification_settings.login_alerts`
   (e-mail at every new sign-in, sent by Core), nullable booleans like the other preferences (NULL = application default).
   Expand only; `core_api` writes them through its existing grants. Classified `preferences` / `delete` in the inventory.
   Deploy it before the Core_API release that reads them. Test `tests/57_settings_v2_columns_test.sql`.

38. **`mair-904-01`–`02`** (`releases/v4.0.0/11`–`12`) — suspended accounts (MAIR-904): `users_status_check` accepts
   `suspended` (expand only; added `NOT VALID`, validated by `02` in its own transaction). A suspended account keeps its rows (roles, groups, factors) but `is_admin()` and
   `check_access()` deny it like an archived one; Core sets and clears the status (`POST
   /api/v1/admin/users/{id}/suspend` / `reactivate`), revokes its sessions (so every API refuses its JWTs
   through the revocation list) and refuses its sign-in. No API role reads `users.status`.
   The rollback puts the suspended accounts back to `offline`. Test `tests/58_users_suspended_test.sql`.

39. **`mair-916-01`, `mair-923-01`–`02`** (`releases/v4.0.0/13`–`15`) — the rest of the administration V2 (epic MAIR-824),
   expand only, rollback per changeset. `role_modules` (`role_id` → `roles` `ON DELETE CASCADE`, `module` among
   `dashboard`, `projects`, `calendar`, `messages`, `training`, `admin`, `settings`, the entries of the shared navigation),
   filled for the existing roles with every module, Administration for `Admin` only; the repeatable trigger
   `tr_role_modules_protect_admin` (`roles/trigger_protect_admin_module.sql`) refuses (`23514`) to take Administration away
   from `Admin`. `services` (name 1–64 characters, unique whatever the case) and `users.service_id` (`ON DELETE SET NULL`,
   indexed, cleared by `anonymize_user()`). `groups.color`, a name of the charter palette (`blue`, `teal`, `green`,
   `orange`, `purple`, `pink`, `neutral`) or NULL. `core_api` writes `role_modules` and `services` and reads
   `project_groups (group_id)` to count the projects of a group. Test `tests/59_role_modules_services_test.sql`.

40. **`mair-1150-01`, `mair-1143-01`, `mair-1144-01`, `mair-1150-02`** (`releases/v4.0.0/16`–`19`) — E-learning V2
   (epic MAIR-827), expand only, rollback per changeset. `courses.source` (`internal` by default or `platform`,
   `chk_courses_source`): a course of the mairie or one provided with Mairie360. `user_courses.last_activity_at`
   (`TIMESTAMP`, backfilled with the latest start / completion date, index `(user_id, last_activity_at DESC)`), set by
   `fn_update_user_course_progress` at every module write; a module set back to not completed (the learner
   un-ticks it) sends a completed enrolment back to `in_progress` and clears its `completed_at`
   (`tests/69_mair_1323_module_uncompletion_test.sql`). `elearning_settings`, a single row (`id = 1`) holding
   `annual_goal_minutes` (600 by default), the yearly training goal shown to the agents. `course_reminders` (`course_id`,
   `user_id` `ON DELETE CASCADE`, `sent_by` `ON DELETE SET NULL`, `sent_at`): an administrator reminds the agents late
   on a mandatory course; `anonymize_user()` deletes the reminders of the erased agent. `elearning_api` writes
   `course_reminders`, reads and updates `elearning_settings`, and reads `users.service_id` and `services (id, name)`
   for the participation per service. Test `tests/60_elearning_v2_test.sql`.

41. **`mair-817-01`** (`releases/v4.0.0/21`) — start date of an enrolment made by an administrator (MAIR-817): such a
   `user_courses` row is created `not_started` without `started_at`, and `fn_update_user_course_progress` only set it
   when it inserted the row. The function now fills `started_at` on the first activity of an existing enrolment, and
   this changeset backfills the enrolments already started (earliest completed module, else last activity, else
   completion). Data only, empty `<rollback/>`. `tests/60_elearning_v2_test.sql` and the upgrade test cover it.

41. **`mair-773-01`** (`releases/v4.0.0/20`) — stolen sessions (MAIR-773, with the session check of MAIR-772), expand only,
   rollback per changeset. `session_action` gains `STOLEN_SESSION_ATTEMPT` (certain: the session is bound to its device and
   the request came without a valid proof), `SUSPICIOUS_IP_CHANGE` (possible: an unbound session changed address) and
   `IP_CHANGE` (the bound device changed network, no alert); the rollback leaves them (Postgres cannot drop an enum value).
   `sessions.dpop_jkt`, the RFC 7638 thumbprint of the device key a session is bound to (DPoP), NULL when not bound.
   `session_security_alerts` (one per session and level, `uq_session_security_alerts_session_level`; `sent_at`, `attempts`,
   `last_error` for Core's sender, `acknowledged_at` when the agent closes the message of Login). The behaviour lives in
   `repeatable/sessions/fn_session_security.sql`, both `SECURITY DEFINER` and executable by every API role:
   `session_state(session_id, user_id)` (active session of that user, account neither archived nor suspended, plus its
   address and device key: the fallback of API_lib's JWT middleware when the Redis key `session:<sid>` is missing) and
   `report_suspicious_session_use(session_id, user_id, level, ip, device)` (`certain` / `possible`: revokes the session if
   active, logs the attempt and queues one alert, `NOTIFY session_security_alert`; `ip_change`: logs it and moves the
   session's address). `core_api` reads and updates the alerts and reads `connection_logs` (administration journal);
   `anonymize_user()` deletes the alerts. Test `tests/62_session_security_test.sql`.

42. **`mair-776-01`** (`releases/v4.0.0/22`) — every refresh token a session replaced, expand only,
   with its rollback. `session_action` gains `REFRESH_REUSE` (left by the rollback). `session_replaced_refresh_tokens`
   (`token_hash` primary key, `session_id` → `sessions` `ON DELETE CASCADE`, `replaced_at` on the Postgres clock), filled by
   the `SECURITY DEFINER` trigger `tr_keep_replaced_refresh_token` at every change of `sessions.token_hash` and backfilled
   with `previous_token_hash`; no API role reaches it. `report_refresh_token_reuse(hash, grace_seconds, ip, device)`
   (`repeatable/sessions/fn_session_security.sql`, `core_api` only) answers `superseded` for a hash replaced within the
   window while the session is active (concurrent renewal, nothing written), and beyond it logs `REFRESH_REUSE`, revokes an
   active session and queues one `certain` alert (same circuit as `report_suspicious_session_use`). Core_API no longer reads
   `previous_token_hash` / `rotated_at`; dropping them is a later contract step. Test `tests/63_refresh_token_reuse_test.sql`.

43. **`mair-1122-01`–`03`** (`releases/v4.0.0/23`–`25`) — answer of a member to an event invitation (MAIR-1122), expand
   only, rollback per changeset. `01` adds `event_members.participation` (`TEXT NOT NULL DEFAULT 'pending'`) and
   `chk_event_members_participation` (`pending`, `accepted`, `declined`) `NOT VALID`, so the released Calendar_API keeps
   inserting members without naming it; `02` backfills `accepted` for the creators who assigned themselves; `03` validates
   the CHECK in its own transaction. Read and written by the Calendar_API release that follows (per-member participation,
   the caller's answer and the route to give it). Test `tests/64_event_members_participation_test.sql` and the upgrade test.
44. **`mair-1176-01`** (`releases/v4.0.0/26`) — welcome tour state (MAIR-1176): `user_preferences.onboarding_completed`
   `BOOLEAN`, nullable (NULL = not done yet), no backfill so existing accounts see the tour once. Written by Core
   (`PATCH /user/me/preferences/`) through its existing grants, erased with the preferences row by `anonymize_user()`,
   exported by `export_user_data()`. Test `tests/65_onboarding_completed_test.sql` and the upgrade test.
45. **`mair-1228-01`** (`releases/v4.1.0/01`) — trigram GIN indexes of the global search (MAIR-1228): every business
   API's `GET /v1/search` matches `<column> ILIKE '%term%'` on `projects.title` / `description`, `tasks.title`,
   `events.name`, `conversations.title`, `messages.content` and `courses.title`; users already have
   `idx_users_search_text_trgm`. Indexes only, no change an older API sees. Test `tests/66_global_search_trigram_test.sql`.
46. **`mair-1291-01`** (`releases/v4.2.0/01`) — legacy plaintext passwords cleared (MAIR-1291): the authentication
   API refuses every stored value that is not an argon2id hash, so `users.password` is set to `NULL` where it is not
   one (the account goes through the forgotten-password link) and `chk_users_password_hashed` is validated (by
   `create_admin.sql` once the seed has hashed or replaced it, when the changeset could not). The plaintext template
   admin of instances created before MAIR-169 is left to `seed_admin_account()`, which recognises it by that password. No
   rollback (the plaintext values are gone). `migrate_legacy_password()` stays for older APIs but has nothing left to
   migrate. Tests `tests/69_mair_1291_plaintext_passwords_test.sql` and the upgrade test (account 105).
47. **`mair-1337-01`** (`releases/v4.2.0/03`) — trigram GIN index `idx_courses_description_trgm` on
   `COALESCE(description, '')`, the exact expression the e-learning search of Mairie360_API matches (`title ILIKE …
   OR COALESCE(description, '') ILIKE …`): an OR plans through indexes only when both sides have one. Mairie360_API
   must keep writing that expression. Index only. Test `tests/69_courses_description_trigram_test.sql`.
48. **`mair-1314-01`** (`releases/v4.2.0/04`) — terminal `refused` state of `erasure_steps.status`: the
   compliance service records an erasure `anonymize_user()` would refuse instead of retrying it forever, and runs no
   step outside the database for it. Expand only (the CHECK accepts one more value); the rollback turns `refused`
   rows back into `failed`. Test `tests/70_mair_1314_erasure_through_compliance_test.sql`.
49. **`mair-1316-01`** (`releases/v4.2.0/05`) — `connection_logs` (IP address, device) switches from `COLD_STORAGE`, never
   applied, to `DELETE`: `fn_apply_retention_policies()` deletes its rows older than the period (1 year by default).
   The rollback puts `COLD_STORAGE` back. Test `tests/72_mair_1316_connection_logs_retention_test.sql`.
50. **`mair-1317-01`** (`releases/v4.2.0/06`) — `users_audit_log` switches from `COLD_STORAGE`, never applied, to
   `DELETE`: `fn_apply_retention_policies()` deletes its rows older than the period (10 years by default). The
   append-only guard `fn_protect_audit_log` lets a DELETE through only under the transaction-local flag
   `mairie360.audit_retention_cutoff`, for rows older than that date; the run sets it around its DELETE and clears it.
   The rollback puts `COLD_STORAGE` back. Test `tests/73_mair_1317_audit_log_retention_test.sql`.
51. **`mair-1415-01`** (`releases/v4.2.0/07`) — password history (MAIR-1415, epic MAIR-1414): `password_history`
   (`id` BIGINT identity, `user_id` → `users` `ON DELETE CASCADE`, `password` argon2id hash only,
   `chk_password_history_password_hashed`, same pattern as `chk_users_password_hashed`, `created_at`), index
   `(user_id, created_at DESC, id DESC)`. Filled by the repeatable trigger `tr_users_password_history`
   (`users/trigger_password_history.sql`, function `fn_users_password_history()`, `SECURITY DEFINER`,
   `AFTER UPDATE OF password ON users`): when the old value is an argon2id hash and the password changes, the old hash
   is kept, then only the five most recent rows of the account. Whichever role writes `users.password` (auth_api,
   mairie360_api, core_api) the history follows; only `auth_api` reads it (SELECT), so that the authentication API
   refuses a password used recently (MAIR-1416). `anonymize_user()` deletes it after clearing the password (that
   clearing itself keeps a row), `export_user_data()` lists the rows without the hash, `fn_compliance_scan()` checks
   it. No backfill. Test `tests/69_password_history_test.sql`.
52. **`mair-1477-01`–`02`** (`releases/v4.2.0/08`–`09`) — `01` replaces the partial `idx_user_backup_codes_user_id`
   (unused codes only) by a full index on `user_id`: the administration list reads the used codes too. `02`
   sets `jit = off` on the database: compiling cost more than the short queries of the APIs. A dump restored without
   its database settings loses it. Rollback per changeset. Test `tests/74_mair_1477_backup_code_index_jit_test.sql`. `03`
   (`releases/v4.2.0/12`) resets that setting: the business API already turns JIT off on its sessions and tests that
   the database does not.

53. **`mair-1427-01`** (`releases/v4.2.0/10`) — retention of `session_security_alerts` (1 year, address and device of a
   suspicious session) and `messaging_moderation_log` (3 years, snapshot of a deleted message) (MAIR-1427, audit
   METIER-009): two `retention_policies` rows with `DELETE`, applied by `fn_apply_retention_policies()` and read by
   `fn_compliance_scan()` (`created_at`, `performed_at`). Data only; the periods stay the instance's (Deploiment
   `compliance/<org>/retention.yaml` must list them). Test `tests/75_mair_1427_alerts_moderation_log_retention_test.sql`.

54. **`mair-1393-01`** (`releases/v4.2.0/13`) — centralized notifications (MAIR-1393, epic MAIR-1392): `notifications`
   (`id` BIGINT identity, `recipient_id` → `users` `ON DELETE CASCADE`, `type` among `mention`, `task_assigned`,
   `event_invited`, `training_reminder`, `login_alert`, `actor_id` → `users` `ON DELETE SET NULL` (never the recipient,
   `chk_notifications_not_self`), `target` JSONB object with a string `kind` plus the ids of the object and its containers
   and a title, never a body, `created_at`, `read_at`, `email_status` `none` / `pending` / `sent` / `failed` with
   `email_attempts`, `email_last_attempt_at`, `email_sent_at`). Indexes: the list `(recipient_id, created_at DESC, id DESC)`,
   the unread ones, the mailer's queue, and `uq_notifications_login_alert` (one notification per sign-in alert, whichever
   API instance writes it). The business API writes the row in the transaction of the action (`notification::emit`, no
   trigger) and consumes a notification by deleting it. `user_notification_settings` gains `email_frequency`
   (`immediate`, `hourly`, `daily`, NULL = immediate) and `training`. `repeatable/notifications/fn_purge_notifications.sql`
   deletes the read rows and every row past 90 days (`mairie360_api` runs it, and `fn_apply_retention_policies()` too, as a
   `notifications` row of its result); `anonymize_user()` deletes the notifications of the erased agent and clears its
   `actor_id` elsewhere; the compliance scan and purge check both columns and the 90 days. Test
   `tests/77_mair_1393_notifications_test.sql`.

55. **`mair-1467-01`** (`releases/v4.2.0/15`) — one-off purge of the identity (`first_name`, `last_name`, `email`,
   `phone_number`, `phone_country`, `biography`, `job_title`) from `previous_data` / `new_data` of the
   `users_audit_log` rows written before the trigger left it out (v4.1.1), on the model of `mair-286-01`: same key list
   as `fn_audit_and_mutate_user()`, guard disabled for that `UPDATE` only, irreversible (no-op rollback), record in
   `gdpr/purges.md`. Tests `tests/79_mair_1467_audit_log_identity_purge_test.sql` (replays the shipped file) and the
   upgrade test.

Then **`repeatable/changelog-repeatable.xml`** — every changeset here is
   `runOnChange="true"`, so editing the referenced `.sql` re-applies it. This is
   where all views (`v_*`), functions (`fn_*`), triggers, and the admin seed live,
   grouped by domain folder: `access/`, `auth/`, `calendar/`, `common/`,
   `elearning/`, `groups/`, `messages/`, `project/`, `ressources/`, `roles/`,
   `security/`, `sessions/`, `users/`. Order within the file matters: views first,
   then shared helpers, then per-domain functions, then triggers. Adding a `.sql`
   file here does nothing until you also add a `runOnChange="true"` changeset for
   it in `changelog-repeatable.xml`, with an empty `<rollback/>` like the others
   (a rollback only forgets the changeset, the next `update` re-applies the file).

### Rules for changing the schema

- **Never edit a file under `releases/`** once it has shipped — Liquibase tracks
  checksums and will fail. New changesets go in the folder of the git tag that
  will ship them, `releases/vX.Y.Z/` with its `changelog-vX.Y.Z.xml`, created by
  the first change after a tag and `<include>`d from `changelog.xml` (before the
  repeatable include). Name it after the version semantic-release will cut from
  the commits merged since the last tag (`fix` → patch, `feat` → minor, breaking →
  major) and close it with a `tag-vX.Y.Z` changeset. Every changeset carries a
  `<rollback>`. A schema change needs a commit type that releases (`fix:`,
  `feat:`…), not `chore:` / `refactor:`.
- **Identity of new changesets (MAIR-491).** The changelog of a new folder sets
  `logicalFilePath="releases"` on its `<databaseChangeLog>`, and its changesets are
  named after their ticket, `id="mair-<n>-NN"` (`author="dev"`), plus
  `id="tag-vX.Y.Z"` for the closing tag. Their identity then does not depend on the
  folder: when the folder has to be renamed (another `feat` merged before the prod
  release turned `v3.0.1` into `v3.1.0`, as MAIR-502 did), dev and staging do not run them again,
  and only the renamed `tag-vX.Y.Z` runs. The `rel-1.X.0-NN` ids are frozen.
- **Release folder gate (CICD `release_folder`, MAIR-491).** Between staging and the
  Prod approval, CICD computes the version `release-prod` will cut (semantic-release
  dry run) and compares the release changesets with the last tag, by identity and
  content. It fails, and the prod release is skipped, when a shipped changeset was
  modified or removed (one holding only a `tagDatabase` may go), when a new changeset
  is outside `releases/v<next>/` or no release is cut, when that folder does not end
  with `tag-v<next>`, or when a new changeset breaks the identity rule above. The job
  summary says what to fix; fix it with a PR (usually a folder rename). To check a
  branch before merging: `python3 <CICD checkout>/actions/release-folder/check_release_folder.py
  . <last tag> <expected version>`.
- **A new `releases/vX.Y.Z/` folder must also be added to `LIQUIBASE_SEARCH_PATH`**
  in `docker-compose.yml`, `docker-compose-test.yml` and
  `bench/docker-compose-bench.yml` — the changesets use
  `sqlFile path="NN__x.sql"` and Liquibase resolves those against the search path,
  not the changelog dir. Miss this and `update` fails with a file-not-found.
- **Expand/contract.** The APIs of the release in prod must keep working on the schema
  of the next one, so that they can be rolled back without restoring the database. A
  release only *expands* (new table, nullable or defaulted column, new function, view or
  index); dropping, renaming or tightening (`DROP` of a column, table, view, function or
  type, `RENAME`, `ALTER COLUMN … TYPE`, `SET NOT NULL`, a `NOT NULL` column without
  default) is a *contract* step that waits for a later release, once no deployed version
  uses the old element. `./expand_contract_test.sh` (run by `./test.sh`, so in CI) fails
  on every such statement new since the newest `vX.Y.Z` tag (the release in prod, since
  only `promote-prod` cuts tags; `EXPAND_CONTRACT_BASELINE` overrides it). Not counted:
  `*.rollback.sql`, a drop of a function or procedure followed in the same file by the
  same object with the same signature (the repeatable drop-and-recreate pattern; a drop
  without argument list must bring every released overload back), a view recreated with
  the definition it had at the baseline (another definition may have lost a column: it
  needs a marker; a table or type recreated that way still counts, its rows or members are
  lost), a drop of
  an object the baseline never had (a `DROP FUNCTION` without argument list names every
  overload; `OUT` arguments are not part of a signature), a `format()` template
  (`DROP TABLE public.%I`). A column-level statement already in the baseline counts as
  released only on the same table (quoted identifiers keep their case). `ADD` without
  `COLUMN` counts as a column. A contract step accepted although the previous release
  still uses the element (Keycloak's objects, removed from every service in v4.0.0) is
  listed in `tests/expand_contract/accepted.json` with its file, statement and reason; an
  entry that matches nothing fails. A contract step carries
  `-- contract: vX.Y.Z` (the released expand step, at or before the baseline) on its line
  or in the comment block right above it; a statement that does not break the previous
  release although it looks destructive (a column a trigger fills for the writers that
  omit it) carries `-- expand-safe: <why>`. Changing a function's signature is a contract
  step: add the new signature, keep the old one until the APIs stop calling it. Tests:
  `tests/expand_contract/mair_648_expand_contract_test.py`.
- **Repeatable objects** (views/functions/triggers) *are* meant to be edited in
  place. Write them idempotently: `CREATE OR REPLACE` for functions/views,
  `DROP … IF EXISTS` + recreate for triggers, and `DROP FUNCTION IF EXISTS` first
  when changing a function's signature (see `access/fn_check_access.sql`).
- If a repeatable object depends on a schema change, the schema change must land as
  a new `releases/` changeset in the same PR.

## Key domain concepts

- **Two-tier access control.** Global RBAC (`roles` → `rights` → `permissions` →
  `resources`) plus row-level `access_control` (ACL) entries keyed by
  `resource_instance_id` and granted to either a `user_id` or a `group_id` (XOR
  constraint). `check_access(user_id, resource_name, action, instance_id)` in
  `repeatable/access/fn_check_access.sql` is the single entry point callers use;
  it returns an int status and dynamically queries `public.<resource_name>` by id,
  only for names listed in `resources` (-1 otherwise). It is executable by the API
  roles only, not PUBLIC. Archived users keep their `user_roles` (so `restore_user`
  gives them back) but `is_admin()` and `check_access()` deny them. A user holds at most one
  role (`user_roles` is keyed by `user_id`, MAIR-564).
- **Soft delete.** `users` is never hard-deleted. `DELETE` goes through the
  `v_users_active` / `v_users_archived` views, which have `INSTEAD OF` triggers
  that set `is_archived = TRUE` and `status = 'archived'`. `restore_user(id)`
  reverses it. Filtered index `idx_users_not_archived` stands in for partitioning.
- **Immutable audit.** `users_audit_log` is append-only: trigger `tr_immutable_audit`
  (`users/fn_protect_audit_log.sql`) raises `users_audit_log is append-only` (SQLSTATE
  `P0001`) on any `DELETE`/`UPDATE`, except the pseudonymisation `UPDATE` of the GDPR
  erasure (`mairie360.audit_pseudonymize`) and the retention `DELETE` of rows past the
  period (`mairie360.audit_retention_cutoff`). `access_logs` has **no trigger**: it is
  protected by privileges only — the API roles have no privilege on it (asserted by
  `tests/20_api_roles_test.sql`) and `check_access()` (SECURITY DEFINER) is the only
  writer. A superuser or the table owner can still change it. Tests assert both.
  `access_logs` is `PARTITION BY RANGE (timestamp)` with a `DEFAULT`
  partition.
- **Protected rows.** Triggers block renaming/deleting critical roles
  (`roles/fn_protect_critical_roles.sql`, `fn_protect_role_names.sql`). The admin
  user is row `id = 1`, seeded by `seed_admin_account()` in
  `repeatable/common/create_admin.sql` from `-Dadmin_email` / `-Dadmin_password`
  (argon2id hash). The public template account (`admin@example.invalid`) is only
  seeded with `-Dallow_template_admin=true` (both compose files here; e2e and the
  API/BFF test stacks must pass it too). Without credentials nor that flag the
  migration fails while `id = 1` is missing or still the template account.
- **Roles of the two APIs of the merged platform.** `mairie360_api` (the single business API) and
  `auth_api` (the authentication API) are created next to the per-API roles below, which stay until
  nothing connects with them. Each has its own section at the end of `api_grants.sql`.
  `auth_api` only reaches accounts, sessions and second factors, column by column: it reads the
  credentials and state a sign-in checks, updates `users (password, first_connect, email)`,
  inserts, rotates and revokes sessions, renames a passkey and acknowledges a stolen-session alert
  (the two things its sign-in screens let an agent do on their account), and has no privilege on a business table, on
  `check_access()` nor on account management. `mairie360_api` holds the business domains and
  manages accounts, but never reads `users.password` (left out of its grant on `users` and on the
  three views that carry its columns: checking a password is the authentication API's business),
  never opens, rotates nor deletes a session (it only sets `revoked_at`), and only closes a
  stolen-session alert. `tests/68_mair_1239_api_roles_test.sql` runs, as each role, one statement
  per privilege on every column of every relation of `public` and compares what passes with a
  matrix written in the test: **a new table or grant for one of these roles must be added to that
  matrix**, or the suite fails. Mind the wildcard entries (`*`, `* but password`): a column added
  to a table a role reaches as a whole is granted and expected at once, so the suite passes
  without a matrix edit. Decide for each role whether it may read and write the new column, and
  turn the entry into an explicit list when it may not (as for `users.password`). It also pins their sequences and the `SECURITY DEFINER`
  functions they may call, signature by signature. Several roles may write `sessions.revoked_at`;
  `tr_00_keep_session_revocation` keeps the first date, so none of them can reopen a session. `api_grants.sql` now also revokes the function privileges of the API
  roles before it grants them again.
- **Sessions** have server-computed expiration and archive/logout triggers
  (`repeatable/sessions/*`, `auth/fn_logout_on_archive.sql`).
- **Maintenance roles.** `metrics_exporter` (member of `pg_monitor`, no table of the schema) and
  `retention_job` (`SELECT (table_name, retention_period)` and `UPDATE (retention_period)` on
  `retention_policies`, `EXECUTE` on `fn_apply_retention_policies()` only) are the login roles of
  Deploiment's Postgres exporter and retention CronJob, so neither runs as the superuser.
  `repeatable/security/maintenance_roles.sql` (`runAlways`, after `api_grants.sql`) creates them from
  `-Dmetrics_exporter_password` / `-Dretention_job_password` like the API roles, and revokes then
  grants again on every run. `tests/69_mair_1301_maintenance_roles_test.sql`.
- **Per-API Postgres roles (MAIR-114).** `core_api`, `project_api`,
  `calendar_api`, `message_api`, `elearning_api` and `compliance_api`
  (MAIR-556, shared grants only: JWT middleware + `check_access`) are created by
  `repeatable/security/api_roles.sql`, and their privileges are set by
  `repeatable/security/api_grants.sql`. Both files are `runAlways` and are the
  last changesets. Passwords come from `-D<role>_password` changelog parameters
  (Deploiment's Liquibase job, and both compose files locally). Without them, a
  new role is created `NOLOGIN` and an existing role keeps its password.
  `api_grants.sql` revokes everything, then grants again: a **new table or view
  is unreachable by every API until you add it there**. `20_api_roles_test.sql`
  pins each role's writable tables. Since MAIR-556 the API tests
  (`mairie360_api_lib` `test_setup`) pass `-D<role>_password` and run the
  application code as the API's role, so a missing grant fails the API's CI:
  the fix belongs here. Every API reads `users (id, email, is_archived)`: the
  lib's JWT middleware checks the account. Functions and triggers run with the calling
  API's rights, so a trigger that writes logs/audit or touches another domain's
  tables must be `SECURITY DEFINER SET search_path = public, pg_temp` (see
  `fn_archive_user`, `check_access`, and the session log triggers).

## Tests

`tests/NN_*.sql` are pgTAP scripts (`SELECT plan(N); … SELECT * FROM finish();`)
wrapped in `BEGIN/ROLLBACK`. `docker-compose-test.yml` runs migrations, installs
the `pgtap` extension, then `pg_prove`s the whole directory (glob `tests/*.sql`, so
the `_test` suffix is not load-bearing — `15_performance_indexes.sql` and
`16_default_bigint.sql` are schema-invariant checks that don't follow it). When you
add a function/trigger/view, add or extend the matching numbered test file and keep
the `plan(N)` count in sync.

**GDPR inventory (MAIR-285).** `gdpr/inventory.yaml` classifies every column of every
`public` table (partitions excluded): `personal` columns carry `category`, `erasure`
(`delete` / `anonymize` / `keep`, the target behaviour MAIR-289 implements), `visibility`,
optionally `audit_log: false` (audited table `users` only) and a `note`; the others are
listed under `not_personal`. It is not checked by `./test.sh`: the `gdpr_inventory` job of
CICD's `promote-prod.yml` (`stack: database`, CICD v5.2.2, `actions/promote/gdpr-inventory`)
runs before the Prod approval, migrates an empty database with the staging images of the promoted
commit and skips the prod release on a gap (unclassified column,
stale entry, column referencing `users` that is not an `identifier`); its summary lists the
inventory changes since the last tag for the Prod approver and Claude's proposals for the
missing columns. Update the inventory in the PR that adds, renames or drops a column, or the
next prod release stops.

**Erasure and export (MAIR-289, `repeatable/users/anonymize_user.sql`).** `anonymize_user(p_user_id INT)
RETURNS JSONB` (SECURITY DEFINER, executable by `core_api`) follows the `erasure` of the inventory:
private events of the user deleted, the other events, groups and projects handed over to the lowest
active administrator, the `delete` rows removed, the account archived then its identity cleared
(`Anonymized User`, `anonymized-<id>@anonymized.invalid`, no password, phone, photo, biography),
its `users_audit_log` identity keys replaced by `sha256:` hashes salted with a random value drawn
per erasure and never stored, so they cannot be reversed by hashing guesses
(`fn_pseudonymize_identity(data, user_id, salt)`; the
guard `fn_protect_audit_log` lets only that rewrite through, under the transaction-local flag
`mairie360.audit_pseudonymize`). It returns `{ user_id, already_anonymized, handed_over_to,
deleted_private_events, revoked_sessions }`: Core publishes the sessions to the revocation list.
Refused for id 1 and without another active admin; idempotent; `restore_user()` refuses an
anonymized account (`is_user_anonymized()`). The erasure goes through the compliance service:
the business API first asks `fn_erasure_refusal(user_id)` (`unknown_user`, `seeded_admin`, `no_admin` or NULL,
read-only) and the compliance service runs the Resend step, then `anonymize_user()`, then S3, Redis and the
backup key. The accounts archived (last `ARCHIVE` of the audit log) for longer than the `users` policy are
listed by `fn_archived_overdue_users()`, for the compliance service to erase them the same way. Until it
does, `fn_apply_retention_policies()` keeps anonymizing them (`fn_anonymize_archived_users(interval)`, the
`ANONYMIZE` policy): without that call nothing would erase them; remove it once the compliance service
erases the listed accounts. What the scan reports as
`erased_user_data` is removed by `fn_purge_erased_user_data()` (`compliance_api`): rows left in the tables
`fn_erased_user_tables()` lists (shared with the scan) and identity columns left on an anonymized account,
cleared like `anonymize_user()` does with its audit rows pseudonymized again; `compliance_api` also runs
`fn_apply_retention_policies()` on a `retention_overdue` finding. Test `tests/71_mair_1315_purge_erased_user_data_test.sql`. `export_user_data(p_user_id INT) RETURNS JSONB`
(`core_api`) returns the users row without password and, per foreign key to `users` plus the audit
and moderation logs, the rows of the user without credentials; where the user only authored the
action (`users_audit_log.action_by`, `messaging_moderation_log.performed_by`) the snapshots /
content, which describe someone else, are left out. `tests/41_gdpr_erasure_test.sql`:
no value of an anonymized marker left in any text / JSON / bytea column, export covering every
identifier column of the inventory, retention run anonymizing a back-dated archive only.

**Redis keys (MAIR-499).** The inventory's `redis` section lists every Redis key the APIs and BFFs
write (`<role>:<key>` with `{...}` for the variable part, and the shared `revoked:{session_id}`),
whether it is personal, its category and its longest TTL: every Redis write carries a TTL
(`mairie360_api_lib` 4.0.0, `@mairie360/bffs-lib` `createTtlRedis`, Semgrep rules of the CICD). A
new key shape goes into the section in the PR that adds it; the CICD parser checks the format
(`parseRedisSection`).

**Inventory in the migrations image (MAIR-500).** `liquibase/Dockerfile` copies `gdpr/inventory.yaml`
to `/gdpr/inventory.yaml` of the `liquibase-migrations` image: the sealed backups of Devops/Deploiment
(`backup.sealing`) read it from the image of the deployed schema, so the inventory and the schema
always match.

**GDPR schema tests (MAIR-286).** `docker-compose-test.yml` loads the inventory into
`gdpr_test.inventory` (`tests/gdpr/inventory_to_sql.py`, `python3-yaml` in the tester image)
before `pg_prove`; `tests/40_gdpr_schema_test.sql` reads it: no `audit_log: false` column in
`users_audit_log`, the `ON DELETE` of each foreign key to `users` against its `erasure` (`delete`
→ `CASCADE`, `anonymize` / `keep` → anything but `CASCADE`), no API role but `core_api` reading a
`credentials` column, the `users` columns each API role reads (pinned, change them with
`api_grants.sql`), argon2id hashes only. The exclusion list of `fn_audit_and_mutate_user()` is
written in the function and checked against the inventory: change both. The upgrade test checks
the purge of `mair-286-01`.

## Known inconsistencies (don't "fix" incidentally)

- The repeatable folder is spelled `ressources/` (French) but the table and the
  resource name it serves are `resources` (English). Match the existing spelling
  of whichever you're referencing.
- `tmp/archives_tests.sql` is scratch, not wired into `pg_prove` or Liquibase.
- Test filenames are noisy: some carry a `_test` suffix and some don't, and
  `13_projec_test.sql` is misspelled. `16_default_bigint.sql` actually asserts
  every table has a primary key, not anything about bigint defaults.
- Postgres/Liquibase versions differ on purpose-or-neglect across images:
  `Dockerfile` (pg 18.6, Renovate-managed), `tests/db.Dockerfile` (pg 18.3),
  `tests/test.Dockerfile` (pg 16 + Liquibase 4.25.1), `liquibase/Dockerfile`
  (Liquibase 5.0.4 pinned by digest, JDBC driver checked by sha256, no test
  tooling).
- No credential file is tracked: `.env` and `liquibase/liquibase.properties` are gitignored and only
  their `.example` copies (no value) are committed; the compose files do not read them, they inject
  `LIQUIBASE_COMMAND_*` env vars and use db `core`. `./no_default_credentials_test.sh` (run by
  `./test.sh`) keeps it that way.
- `DATABASE.md` is an early design sketch and does **not** match the shipped
  schema (e.g. it shows a `modules` table and a bcrypt `CHAR(60)` password;
  `01__init_tables.sql` is authoritative). Treat the `releases/` SQL as the source
  of truth.

## Pull request reviewers

Every PR requests a review from the whole team, minus its author: `CarolinHugo`, `LAURETbenjamin`, `MathTek` and `Quentintnrl` (`gh pr create … --reviewer CarolinHugo,LAURETbenjamin,MathTek`). `.github/CODEOWNERS` makes GitHub request them automatically as well.

## Promotion to staging and prod (MAIR-494)

A push to `main` only releases dev (`cicd.yml` stops at `release-dev`). Staging and prod are manual:
`gh workflow run promote-staging.yml -R mairie360/Database` (main's newest commit) or `gh workflow run promote-staging.yml -R mairie360/Database -f sha=SHA` (a given commit), then the same with `promote-prod.yml`
(environments `Staging` / `Prod`). Staging refuses a commit without `dev-<sha>` and a green main run, and runs
no extra gate (tests and schema bench run in the main pipeline) on that image; prod refuses one without `staging-<sha>` and tags the version semantic-release computes
for that commit. `cicd.yml`, `promote-staging.yml` and `promote-prod.yml` pin the same mairie360/CICD release.
