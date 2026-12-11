#!/usr/bin/env bash
# migration-replay.sh
#
# Applies all migrations to a local Supabase instance and runs fixture
# assertions P-02, P-04, X-01 to X-13 and R9-6, plus the SEC-01 grant check.
# Once the migrations apply, every check runs even if one fails. Any failure
# still makes the script exit with an error. Just before 031, it adds the rows
# X-05 uses to check 031's one-off clean-ups. Just before 033, it checks that 033
# refuses data that breaks its rules and changes nothing.
#
# Prerequisites:
#   - supabase start has already been run (local Supabase Docker stack is up)
#   - Alternatively, set LOCAL_DB_URL env var to point at a Supabase branch
#
# Usage:
#   bash scripts/migration-replay.sh
#
# Fallback (if Docker unavailable in CI):
#   Set LOCAL_DB_URL to a Supabase branch URL and use:
#   supabase db push --db-url "$LOCAL_DB_URL"

set -euo pipefail

# Resolve local DB URL from supabase status if not provided
LOCAL_DB_URL="${LOCAL_DB_URL:-postgresql://postgres:postgres@127.0.0.1:54322/postgres}"

if [[ -z "$LOCAL_DB_URL" ]]; then
  echo "ERROR: LOCAL_DB_URL is not set and could not be determined from supabase status."
  echo "Run 'supabase start' first, or set LOCAL_DB_URL to a Supabase branch DB URL."
  exit 1
fi

echo "==> Using DB URL: $LOCAL_DB_URL"

# Determine script directory for relative paths
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_ROOT="$(cd "$SCRIPT_DIR/.." && pwd)"

# Apply all migrations in filename order.
# ON_ERROR_STOP is essential: without it psql prints errors and exits 0,
# which green-washed replays for months (014's revokes on then-missing
# partnership functions errored invisibly until 013b backfilled them).
# Rows that app versions and rules from before 031 could leave. Added at 030, just
# before 031, so X-05 can check what 031's one-off clean-ups did. X-05 removes them.
read -r -d '' SEED_BEFORE_031 <<'SQL' || true
-- Rows that app versions and rules from before 031 could leave, so X-05 can check 031's
-- one-off clean-ups. Applied at 030, just before 031. X-05 removes them.
CREATE FUNCTION pg_temp.id(p TEXT) RETURNS UUID LANGUAGE sql IMMUTABLE AS
$$ SELECT md5('x05-' || p)::uuid $$;

CREATE FUNCTION pg_temp.act(p TEXT) RETURNS VOID LANGUAGE plpgsql AS $$
BEGIN
  PERFORM set_config('request.jwt.claims', json_build_object('sub', pg_temp.id(p))::text, true);
  PERFORM set_config('role', 'authenticated', true);
END $$;

DO $$
BEGIN
  INSERT INTO auth.users (id, email, encrypted_password, email_confirmed_at, created_at, updated_at, raw_app_meta_data, raw_user_meta_data, aud, role)
  SELECT pg_temp.id(n), 'x05-' || n || '-test@example.com', 'x', now(), now(), now(), '{}', '{}', 'authenticated', 'authenticated'
  FROM unnest(ARRAY['m0', 'c0', 'p0', 'r0', 'm1', 'x1', 'x2', 'h0', 'c2', 'p2']) n;
  INSERT INTO organizations (id, name, created_by) VALUES
    (pg_temp.id('so'), 'X05 Seed Org', pg_temp.id('m0')),
    (pg_temp.id('so2'), 'X05 Seed Org Two', pg_temp.id('x2'));
  INSERT INTO org_memberships (org_id, user_id, role, accepted_at) VALUES
    (pg_temp.id('so'), pg_temp.id('m0'), 'manager', now()),
    (pg_temp.id('so'), pg_temp.id('c0'), 'crew', now()),
    (pg_temp.id('so'), pg_temp.id('r0'), 'crew', now()),
    (pg_temp.id('so'), pg_temp.id('m1'), 'manager', now()),
    (pg_temp.id('so'), pg_temp.id('x1'), 'manager', now()),
    (pg_temp.id('so'), pg_temp.id('p0'), 'crew', now()),
    (pg_temp.id('so'), pg_temp.id('h0'), 'crew', now()),
    (pg_temp.id('so'), pg_temp.id('c2'), 'crew', now()),
    (pg_temp.id('so2'), pg_temp.id('p2'), 'manager', now()),
    (pg_temp.id('so2'), pg_temp.id('m1'), 'crew', now());
  INSERT INTO vessels (id, org_id, name) VALUES (pg_temp.id('sv'), pg_temp.id('so'), 'X05 Seed Vessel');
  INSERT INTO crew_positions (id, vessel_id, title) VALUES
    (pg_temp.id('spc'), pg_temp.id('sv'), 'X05 Seed Deck'),
    (pg_temp.id('spm'), pg_temp.id('sv'), 'X05 Seed Purser'),
    (pg_temp.id('spr'), pg_temp.id('sv'), 'X05 Seed Steward'),
    (pg_temp.id('sp1'), pg_temp.id('sv'), 'X05 Seed Mate'),
    (pg_temp.id('spx'), pg_temp.id('sv'), 'X05 Seed Bosun'),
    (pg_temp.id('sph'), pg_temp.id('sv'), 'X05 Seed Engineer');
  INSERT INTO crew_assignments (position_id, user_id, start_date) VALUES
    (pg_temp.id('spc'), pg_temp.id('c0'), CURRENT_DATE - 60),
    (pg_temp.id('spm'), pg_temp.id('m0'), CURRENT_DATE - 60),
    (pg_temp.id('spr'), pg_temp.id('r0'), CURRENT_DATE - 60),
    (pg_temp.id('sp1'), pg_temp.id('m1'), CURRENT_DATE - 60),
    (pg_temp.id('spx'), pg_temp.id('x1'), CURRENT_DATE - 60),
    (pg_temp.id('sph'), pg_temp.id('h0'), CURRENT_DATE - 60);
  INSERT INTO partnerships (inviter_id, invitee_id, invitee_email, status) VALUES
    (pg_temp.id('c0'), pg_temp.id('p0'), 'x05-p0-test@example.com', 'accepted'),
    (pg_temp.id('c2'), pg_temp.id('p2'), 'x05-p2-test@example.com', 'accepted');

  -- Rows from the crew app, including an old version's Lock in and split day
  PERFORM pg_temp.act('c0');
  INSERT INTO rotations (id, user_id, start_date, end_date, rotation_type, crew_member, created_via, locked, requires_ack) VALUES
    (pg_temp.id('lockin'), pg_temp.id('c0'), '2040-01-01', '2040-01-05', 'off', 'crew_a', 'crew', true, false),
    (pg_temp.id('past'), pg_temp.id('c0'), CURRENT_DATE - 40, CURRENT_DATE - 35, 'off', 'crew_a', 'crew', true, false),
    (pg_temp.id('piece'), pg_temp.id('c0'), '2040-03-01', '2040-03-03', 'off', 'crew_a', 'manager', false, true),
    (pg_temp.id('slock'), pg_temp.id('c0'), '2040-02-01', '2040-02-05', 'onboard', 'crew_a', 'crew', false, false);

  -- A row from the partner's account. The partner is crew in the same organisation.
  PERFORM pg_temp.act('p0');
  INSERT INTO rotations (id, user_id, start_date, end_date, rotation_type, crew_member, locked)
  VALUES (pg_temp.id('partner'), pg_temp.id('c0'), '2040-04-01', '2040-04-05', 'off', 'crew_a', true);

  -- A row from the account of a partner who manages another organisation
  PERFORM pg_temp.act('p2');
  INSERT INTO rotations (id, user_id, start_date, end_date, rotation_type, crew_member, locked)
  VALUES (pg_temp.id('xorg'), pg_temp.id('c2'), '2040-04-10', '2040-04-12', 'off', 'crew_a', true);

  -- The manager's rows: a lock, a locked row, their own days from the crew app and from
  -- management (one of them locked), and a day for the crew member
  PERFORM pg_temp.act('m0');
  PERFORM manager_set_rotation_lock(pg_temp.id('slock'), true);
  INSERT INTO rotations (id, user_id, start_date, end_date, rotation_type, crew_member, created_via, locked)
  VALUES (pg_temp.id('minsert'), pg_temp.id('c0'), '2040-05-01', '2040-05-05', 'off', 'crew_a', 'manager', true);
  INSERT INTO rotations (id, user_id, start_date, end_date, rotation_type, crew_member, locked)
  VALUES (pg_temp.id('selflock'), pg_temp.id('m0'), '2040-06-01', '2040-06-05', 'off', 'crew_a', true);
  PERFORM manager_upsert_rotation(pg_temp.id('m0'), '2040-07-01', '2040-07-05', 'onboard', 'crew_a');
  PERFORM manager_upsert_rotation(pg_temp.id('m0'), '2040-08-01', '2040-08-05', 'onboard', 'crew_a');
  PERFORM manager_set_rotation_lock(
    (SELECT id FROM rotations WHERE user_id = pg_temp.id('m0') AND start_date = '2040-08-01'), true);
  PERFORM manager_upsert_rotation(pg_temp.id('c0'), '2040-09-01', '2040-09-05', 'onboard', 'crew_a');
  -- The manager edits a day the crew member locked, which stays locked
  PERFORM manager_upsert_rotation(pg_temp.id('c0'), '2040-01-01', '2040-01-06', 'off', 'crew_a', pg_temp.id('lockin'));

  -- Another manager, who didn't make the organisation and is crew in another, schedules
  -- their own days and adds a locked day for the crew member
  PERFORM pg_temp.act('m1');
  PERFORM manager_upsert_rotation(pg_temp.id('m1'), '2040-11-01', '2040-11-05', 'onboard', 'crew_a');
  INSERT INTO rotations (id, user_id, start_date, end_date, rotation_type, crew_member, created_via, locked)
  VALUES (pg_temp.id('m1lock'), pg_temp.id('c0'), '2040-11-10', '2040-11-12', 'off', 'crew_a', 'manager', true);

  -- A manager schedules their own days and someone else's, then leaves
  PERFORM pg_temp.act('x1');
  PERFORM manager_upsert_rotation(pg_temp.id('x1'), '2040-12-01', '2040-12-05', 'onboard', 'crew_a');
  PERFORM manager_upsert_rotation(pg_temp.id('c0'), '2040-12-10', '2040-12-12', 'off', 'crew_a');

  -- Someone who made an organisation, with a day of their own marked as the manager's
  PERFORM pg_temp.act('x2');
  INSERT INTO rotations (id, user_id, start_date, end_date, rotation_type, crew_member, created_via)
  VALUES (pg_temp.id('x2own'), pg_temp.id('x2'), '2040-12-20', '2040-12-22', 'off', 'crew_a', 'manager');

  -- A locked row with no history (from before the audit log)
  PERFORM set_config('role', 'postgres', true);
  INSERT INTO rotations (id, user_id, start_date, end_date, rotation_type, crew_member, locked)
  VALUES (pg_temp.id('noaudit'), pg_temp.id('c0'), '2040-10-01', '2040-10-05', 'off', 'crew_a', true);
  DELETE FROM rotation_audit WHERE rotation_id = pg_temp.id('noaudit');

  -- Someone who Locked in past days and was then removed. Their rows were written while
  -- they were aboard.
  PERFORM pg_temp.act('r0');
  INSERT INTO rotations (id, user_id, start_date, end_date, rotation_type, crew_member, locked) VALUES
    (pg_temp.id('rpast'), pg_temp.id('r0'), CURRENT_DATE - 30, CURRENT_DATE - 25, 'onboard', 'crew_a', true),
    (pg_temp.id('rpast2'), pg_temp.id('r0'), CURRENT_DATE - 20, CURRENT_DATE - 15, 'off', 'crew_a', false);
  PERFORM set_config('role', 'postgres', true);
  UPDATE rotation_audit SET created_at = now() - interval '25 days' WHERE user_id = pg_temp.id('r0');
  DELETE FROM org_memberships WHERE org_id = pg_temp.id('so') AND user_id IN (pg_temp.id('r0'), pg_temp.id('x1'));

  -- Someone who Locked in a past day and whose role has since ended. They're still in the
  -- organisation. The row was written while they were aboard.
  PERFORM pg_temp.act('h0');
  INSERT INTO rotations (id, user_id, start_date, end_date, rotation_type, crew_member, locked)
  VALUES (pg_temp.id('hlock'), pg_temp.id('h0'), CURRENT_DATE - 30, CURRENT_DATE - 25, 'onboard', 'crew_a', true);
  PERFORM set_config('role', 'postgres', true);
  UPDATE rotation_audit SET created_at = now() - interval '25 days' WHERE user_id = pg_temp.id('h0');
  UPDATE crew_assignments SET end_date = CURRENT_DATE - 10 WHERE user_id = pg_temp.id('h0');
  -- They accepted before they went aboard. From 033, only roles held while accepted count.
  UPDATE org_memberships SET accepted_at = now() - interval '60 days' WHERE user_id = pg_temp.id('h0');
END $$;
SQL

# Data 033 must refuse to run on. Just before 033 is applied, each is added in a transaction
# that then runs 033 and is never committed: 033 must stop with the error on the first line
# (after "-- expect: ") and leave the database as it was.
read -r -d '' GUARD_033_TWO_VESSELS <<'SQL' || true
-- expect: 033: an organisation has more than one vessel
INSERT INTO auth.users (id, email, encrypted_password, email_confirmed_at, created_at, updated_at, raw_app_meta_data, raw_user_meta_data, aud, role)
VALUES (md5('g033-m')::uuid, 'g033-m-test@example.com', 'x', now(), now(), now(), '{}', '{}', 'authenticated', 'authenticated');
INSERT INTO organizations (id, name, created_by) VALUES (md5('g033-org')::uuid, 'G033 Org', md5('g033-m')::uuid);
INSERT INTO vessels (org_id, name) VALUES (md5('g033-org')::uuid, 'G033 One'), (md5('g033-org')::uuid, 'G033 Two');
SQL

read -r -d '' GUARD_033_OPEN_KEPT <<'SQL' || true
-- expect: 033: a kept role is still current
INSERT INTO auth.users (id, email, encrypted_password, email_confirmed_at, created_at, updated_at, raw_app_meta_data, raw_user_meta_data, aud, role)
VALUES (md5('g033-c')::uuid, 'g033-c-test@example.com', 'x', now(), now(), now(), '{}', '{}', 'authenticated', 'authenticated');
INSERT INTO organizations (id, name, created_by) VALUES (md5('g033-org')::uuid, 'G033 Org', md5('g033-c')::uuid);
INSERT INTO vessels (id, org_id, name) VALUES (md5('g033-v')::uuid, md5('g033-org')::uuid, 'G033 Vessel');
INSERT INTO crew_positions (id, vessel_id, title) VALUES (md5('g033-p')::uuid, md5('g033-v')::uuid, 'G033 Deck');
INSERT INTO crew_assignments (id, position_id, user_id, start_date)
VALUES (md5('g033-r')::uuid, md5('g033-p')::uuid, md5('g033-c')::uuid, CURRENT_DATE - 10);
INSERT INTO removed_crew_history (assignment_id, org_id, until)
VALUES (md5('g033-r')::uuid, md5('g033-org')::uuid, CURRENT_DATE - 1);
SQL

read -r -d '' GUARD_033_DELETE_POLICY <<'SQL' || true
-- expect: 033: vessels has another delete policy
CREATE POLICY "G033 delete" ON public.vessels FOR DELETE TO authenticated USING (false);
SQL

read -r -d '' GUARD_033_ALL_POLICY <<'SQL' || true
-- expect: 033: vessels has another delete policy
CREATE POLICY "G033 all" ON public.vessels FOR ALL TO authenticated USING (false);
SQL

# What a refused migration mustn't change
db_shape() {
  psql "$LOCAL_DB_URL" -v ON_ERROR_STOP=1 --tuples-only --no-align -c \
    "SELECT (SELECT count(*) FROM pg_class) || '/' || (SELECT count(*) FROM pg_proc) || '/' ||
            (SELECT count(*) FROM pg_trigger) || '/' || (SELECT count(*) FROM pg_policy) || '/' ||
            (SELECT count(*) FROM public.organizations)"
}

check_guard() {
  local name="$1" seed="$2" migration="$3" expect before after output status=0
  expect=$(sed -n 's/^-- expect: //p' <<<"$seed")
  before=$(db_shape)
  output=$({ echo 'BEGIN;'; printf '%s\n' "$seed"; printf "\\\\i '%s'\n" "$migration"; } \
    | psql "$LOCAL_DB_URL" -v ON_ERROR_STOP=1 --quiet 2>&1) || status=$?
  after=$(db_shape)
  if [[ "$status" -ne 0 && -n "$expect" && "$before" == "$after" ]] && grep -qF "ERROR:  $expect" <<<"$output"; then
    echo "    $(basename "$migration") refuses $name"
    return 0
  fi
  echo "ERROR: $(basename "$migration") didn't refuse $name and change nothing (psql exit $status):"
  echo "$output"
  echo "Before: $before"
  echo "After:  $after"
  exit 1
}

echo "==> Applying migrations..."
for migration in "$REPO_ROOT"/migrations/*.sql; do
  if [[ "$(basename "$migration")" == 031_* ]]; then
    echo "    Adding the rows X-05 checks 031's clean-ups on"
    psql "$LOCAL_DB_URL" -v ON_ERROR_STOP=1 --quiet <<<"$SEED_BEFORE_031"
  fi
  if [[ "$(basename "$migration")" == 033_* ]]; then
    check_guard "two vessels in one organisation" "$GUARD_033_TWO_VESSELS" "$migration"
    check_guard "a kept role that's still current" "$GUARD_033_OPEN_KEPT" "$migration"
    check_guard "another delete policy on vessels" "$GUARD_033_DELETE_POLICY" "$migration"
    check_guard "a policy for every command on vessels" "$GUARD_033_ALL_POLICY" "$migration"
  fi
  echo "    Applying: $(basename "$migration")"
  psql "$LOCAL_DB_URL" -v ON_ERROR_STOP=1 -f "$migration"
done

echo "==> All migrations applied successfully."

# Run lint to check for Performance Advisor warnings (SCHEMA-03)
echo "==> Running supabase db lint..."
if command -v supabase &>/dev/null; then
  supabase db lint --db-url "$LOCAL_DB_URL" || true
else
  echo "    (supabase CLI not available — skipping lint; CI will catch lint warnings)"
fi

# ---------------------------------------------------------------------------
# run_fixture NAME MARKER DESCRIPTION < SQL
#
# Passes only if psql succeeds AND prints the marker. Without ON_ERROR_STOP,
# psql carries on after a failed DO block and still prints the marker, so every
# fixture used to report PASSED even when its assertion failed.
# ---------------------------------------------------------------------------
check_fixture() {
  local name="$1" marker="$2" description="$3" output status=0
  output=$(psql "$LOCAL_DB_URL" -v ON_ERROR_STOP=1 --tuples-only --no-align 2>&1) || status=$?
  if [[ "$status" -eq 0 ]] && grep -qx "$marker" <<<"$output"; then
    echo "==> $name fixture: PASSED ($description)"
    return 0
  fi
  echo "==> $name fixture: FAILED (psql exit $status)"
  echo "$output"
  return 1
}

# Keep going after a failure, so a known one can't hide the checks after it.
# The script still fails at the end.
FAILED=()
run_fixture() {
  check_fixture "$@" || FAILED+=("$1")
}

# Self-test: a failing assertion must fail the fixture, or no result below means anything
echo "==> Checking that a failing fixture is reported..."
if SELFTEST=$(check_fixture "SELFTEST" SELFTEST_OK "must not pass" <<'SQL'
DO $$ BEGIN RAISE EXCEPTION 'SELFTEST'; END $$;
SELECT 'SELFTEST_OK';
SQL
); then
  echo "ERROR: a fixture that raised an exception was reported as passed."
  exit 1
fi
# A failed connection would also fail the fixture, so check it was the exception
if ! grep -q 'ERROR:.*SELFTEST' <<<"$SELFTEST" || grep -qx 'SELFTEST_OK' <<<"$SELFTEST"; then
  echo "ERROR: the fixture self-test didn't fail as expected:"
  echo "$SELFTEST"
  exit 1
fi

# ---------------------------------------------------------------------------
# P-02 Fixture: Ended crew_assignment must NOT grant manager access
#
# Setup: Create test users, org, vessel, position, assignment with
#        end_date = CURRENT_DATE - 1 (ended yesterday) and an org_membership
#        for the manager user. Set auth context for the manager.
# Assert: is_manager_of_user(target_user_id) returns FALSE because the
#         assignment is ended.
# ---------------------------------------------------------------------------
echo "==> Running P-02 fixture (ended assignment must not grant manager access)..."

run_fixture "P-02" P02_OK "ended assignment correctly returns false" <<'SQL'
DO $$
DECLARE
  v_manager_id   UUID := gen_random_uuid();
  v_crew_id      UUID := gen_random_uuid();
  v_org_id       UUID;
  v_vessel_id    UUID;
  v_position_id  UUID;
  v_result       BOOLEAN;
BEGIN
  -- Insert test users into auth.users (bypassing auth triggers for test data)
  INSERT INTO auth.users (id, email, encrypted_password, email_confirmed_at, created_at, updated_at, raw_app_meta_data, raw_user_meta_data, aud, role)
  VALUES
    (v_manager_id, 'p02-manager-test@example.com', 'x', now(), now(), now(), '{}', '{}', 'authenticated', 'authenticated'),
    (v_crew_id,    'p02-crew-test@example.com',    'x', now(), now(), now(), '{}', '{}', 'authenticated', 'authenticated')
  ON CONFLICT (id) DO NOTHING;

  -- Create org owned by manager
  INSERT INTO organizations (id, name, created_by)
  VALUES (gen_random_uuid(), 'P02 Test Org', v_manager_id)
  RETURNING id INTO v_org_id;

  -- Both have accepted, so only the assignment's end date can stop access
  INSERT INTO org_memberships (org_id, user_id, role, accepted_at)
  VALUES (v_org_id, v_manager_id, 'manager', now()),
         (v_org_id, v_crew_id, 'crew', now());

  -- Create vessel + position
  INSERT INTO vessels (id, org_id, name)
  VALUES (gen_random_uuid(), v_org_id, 'P02 Test Vessel')
  RETURNING id INTO v_vessel_id;

  INSERT INTO crew_positions (id, vessel_id, title)
  VALUES (gen_random_uuid(), v_vessel_id, 'Chief Officer')
  RETURNING id INTO v_position_id;

  -- Create crew assignment with end_date = yesterday (P-02: ended assignment)
  INSERT INTO crew_assignments (position_id, user_id, start_date, end_date)
  VALUES (v_position_id, v_crew_id, CURRENT_DATE - 30, CURRENT_DATE - 1);

  -- Set auth context to manager
  PERFORM set_config('request.jwt.claims', json_build_object('sub', v_manager_id::text)::text, true);
  PERFORM set_config('role', 'authenticated', true);

  -- Call is_manager_of_user — must return FALSE for ended assignment (P-02)
  SELECT is_manager_of_user(v_crew_id) INTO v_result;

  -- Clean up as superuser: RLS would block or hide these rows for the manager
  PERFORM set_config('role', 'postgres', true);
  DELETE FROM crew_assignments WHERE user_id = v_crew_id;
  DELETE FROM crew_positions WHERE vessel_id = v_vessel_id;
  DELETE FROM vessels WHERE id = v_vessel_id;
  DELETE FROM org_memberships WHERE org_id = v_org_id;
  DELETE FROM organizations WHERE id = v_org_id;
  DELETE FROM auth.users WHERE id IN (v_manager_id, v_crew_id);

  -- Assert: P-02 requires is_manager_of_user to return FALSE for ended assignment
  IF v_result = true THEN
    RAISE EXCEPTION 'P-02 FIXTURE FAILED: is_manager_of_user returned TRUE for ended assignment (end_date = yesterday). The ca.end_date IS NULL OR ca.end_date >= CURRENT_DATE filter is missing or incorrect in is_manager_of_user.';
  END IF;

  RAISE NOTICE 'P-02 PASSED: is_manager_of_user correctly returns false for ended assignment';
END $$;
SELECT 'P02_OK';
SQL

# ---------------------------------------------------------------------------
# P-04 Fixture: a direct write can't make a manager-marked rotation
#
# Setup: a manager who also has a role aboard, in their own auth context.
# Assert: since 031, manager-marked rotations only come from the manager
#         functions. A direct INSERT of one for themselves is skipped (or
#         refused with 42501), and relabelling their own row changes nothing.
# ---------------------------------------------------------------------------
echo "==> Running P-04 fixture (a direct write can't make a manager-marked rotation)..."

run_fixture "P-04" P04_OK "direct writes can't make manager-marked rotations" <<'SQL'
DO $$
DECLARE
  v_manager_id  UUID := gen_random_uuid();
  v_crew_id     UUID := gen_random_uuid();
  v_org_id      UUID;
  v_vessel_id   UUID;
  v_position_id UUID;
  v_own_id      UUID := gen_random_uuid();
  v_insert_ok   BOOLEAN := false;
BEGIN
  -- Insert test users
  INSERT INTO auth.users (id, email, encrypted_password, email_confirmed_at, created_at, updated_at, raw_app_meta_data, raw_user_meta_data, aud, role)
  VALUES
    (v_manager_id, 'p04-manager-test@example.com', 'x', now(), now(), now(), '{}', '{}', 'authenticated', 'authenticated'),
    (v_crew_id,    'p04-crew-test@example.com',    'x', now(), now(), now(), '{}', '{}', 'authenticated', 'authenticated')
  ON CONFLICT (id) DO NOTHING;

  -- Create org, vessel, position
  INSERT INTO organizations (id, name, created_by)
  VALUES (gen_random_uuid(), 'P04 Test Org', v_manager_id)
  RETURNING id INTO v_org_id;

  INSERT INTO org_memberships (org_id, user_id, role, accepted_at)
  VALUES (v_org_id, v_manager_id, 'manager', now()),
         (v_org_id, v_crew_id, 'crew', now());

  INSERT INTO vessels (id, org_id, name)
  VALUES (gen_random_uuid(), v_org_id, 'P04 Test Vessel')
  RETURNING id INTO v_vessel_id;

  INSERT INTO crew_positions (id, vessel_id, title)
  VALUES (gen_random_uuid(), v_vessel_id, 'P04 Officer')
  RETURNING id INTO v_position_id;

  -- Assign the crew member (not the manager) so is_manager_of_user(v_crew_id) = true
  INSERT INTO crew_assignments (position_id, user_id, start_date)
  VALUES (v_position_id, v_crew_id, CURRENT_DATE - 10);

  -- Also assign the manager themselves, so they have days of their own
  INSERT INTO crew_assignments (position_id, user_id, start_date)
  VALUES (v_position_id, v_manager_id, CURRENT_DATE - 10);

  -- Set auth context as the manager
  PERFORM set_config('request.jwt.claims', json_build_object('sub', v_manager_id::text)::text, true);
  PERFORM set_config('role', 'authenticated', true);

  -- A direct INSERT of a manager-marked rotation for themselves: skipped, or refused with
  -- 42501. Any other error fails the fixture.
  BEGIN
    INSERT INTO rotations (user_id, start_date, end_date, rotation_type, crew_member, created_via)
    VALUES (v_manager_id, CURRENT_DATE, CURRENT_DATE + 14, 'onboard', 'crew_a', 'manager');
  EXCEPTION
    WHEN insufficient_privilege THEN NULL;
  END;

  -- Their own crew row can't be relabelled either
  INSERT INTO rotations (id, user_id, start_date, end_date, rotation_type, crew_member)
  VALUES (v_own_id, v_manager_id, CURRENT_DATE + 20, CURRENT_DATE + 24, 'off', 'crew_a');
  UPDATE rotations SET created_via = 'manager' WHERE id = v_own_id;

  -- Clean up as superuser: RLS would block or hide these rows for the manager
  PERFORM set_config('role', 'postgres', true);
  v_insert_ok := EXISTS (SELECT 1 FROM rotations WHERE user_id = v_manager_id AND created_via = 'manager');
  DELETE FROM rotations WHERE user_id = v_manager_id;
  DELETE FROM crew_assignments WHERE position_id = v_position_id;
  DELETE FROM crew_positions WHERE id = v_position_id;
  DELETE FROM vessels WHERE id = v_vessel_id;
  DELETE FROM org_memberships WHERE org_id = v_org_id;
  DELETE FROM organizations WHERE id = v_org_id;
  DELETE FROM auth.users WHERE id IN (v_manager_id, v_crew_id);

  IF v_insert_ok THEN
    RAISE EXCEPTION 'P-04 FIXTURE FAILED: a direct write made a manager-marked rotation. Only the manager functions may (rotations_guard_direct_write, 031).';
  END IF;

  RAISE NOTICE 'P-04 PASSED: direct writes can''t make manager-marked rotations';
END $$;
SELECT 'P04_OK';
SQL

# ---------------------------------------------------------------------------
# X-01 Fixture: Crew member must be able to READ a manager-authored rotation
#
# This is the invariant the whole mgmt→crew sync rests on: the management app
# writes rotations for a crew member (created_via='manager'), and the crew
# app's pullRotations reads them under the member's own auth. If the rotations
# SELECT policy loses the user_id = auth.uid() arm, sync silently stops.
# ---------------------------------------------------------------------------
echo "==> Running X-01 fixture (crew can read manager-authored rotation)..."

run_fixture "X-01" X01_OK "crew reads manager-authored rotation" <<'SQL'
DO $$
DECLARE
  v_manager_id  UUID := gen_random_uuid();
  v_crew_id     UUID := gen_random_uuid();
  v_org_id      UUID;
  v_vessel_id   UUID;
  v_position_id UUID;
  v_count       INT;
BEGIN
  INSERT INTO auth.users (id, email, encrypted_password, email_confirmed_at, created_at, updated_at, raw_app_meta_data, raw_user_meta_data, aud, role)
  VALUES
    (v_manager_id, 'x01-manager-test@example.com', 'x', now(), now(), now(), '{}', '{}', 'authenticated', 'authenticated'),
    (v_crew_id,    'x01-crew-test@example.com',    'x', now(), now(), now(), '{}', '{}', 'authenticated', 'authenticated')
  ON CONFLICT (id) DO NOTHING;

  INSERT INTO organizations (id, name, created_by)
  VALUES (gen_random_uuid(), 'X01 Test Org', v_manager_id) RETURNING id INTO v_org_id;
  INSERT INTO org_memberships (org_id, user_id, role, accepted_at)
  VALUES (v_org_id, v_manager_id, 'manager', now()),
         (v_org_id, v_crew_id, 'crew', now());
  INSERT INTO vessels (id, org_id, name)
  VALUES (gen_random_uuid(), v_org_id, 'X01 Vessel') RETURNING id INTO v_vessel_id;
  INSERT INTO crew_positions (id, vessel_id, title)
  VALUES (gen_random_uuid(), v_vessel_id, 'X01 Officer') RETURNING id INTO v_position_id;
  INSERT INTO crew_assignments (position_id, user_id, start_date)
  VALUES (v_position_id, v_crew_id, CURRENT_DATE - 10);

  -- Manager context: write a rotation FOR the crew member, the way the management
  -- app does (it only writes rotations through the manager functions).
  PERFORM set_config('request.jwt.claims', json_build_object('sub', v_manager_id::text)::text, true);
  PERFORM set_config('role', 'authenticated', true);
  PERFORM manager_upsert_rotation(v_crew_id, CURRENT_DATE, CURRENT_DATE + 14, 'onboard', 'crew_a');

  -- Crew context: the member must SELECT it back (this is what sync.ts pulls)
  PERFORM set_config('request.jwt.claims', json_build_object('sub', v_crew_id::text)::text, true);
  SELECT count(*) INTO v_count FROM rotations WHERE user_id = v_crew_id AND created_via = 'manager';

  -- Cleanup as superuser (RLS off)
  PERFORM set_config('role', 'postgres', true);
  DELETE FROM rotations WHERE user_id = v_crew_id;
  DELETE FROM crew_assignments WHERE position_id = v_position_id;
  DELETE FROM crew_positions WHERE id = v_position_id;
  DELETE FROM vessels WHERE id = v_vessel_id;
  DELETE FROM org_memberships WHERE org_id = v_org_id;
  DELETE FROM organizations WHERE id = v_org_id;
  DELETE FROM auth.users WHERE id IN (v_manager_id, v_crew_id);

  IF v_count <> 1 THEN
    RAISE EXCEPTION 'X-01 FIXTURE FAILED: crew member cannot read manager-authored rotation (count=%). The rotations SELECT policy user_id = auth.uid() arm is broken — mgmt→crew sync would silently stop.', v_count;
  END IF;
  RAISE NOTICE 'X-01 PASSED: crew member reads manager-authored rotation';
END $$;
SELECT 'X01_OK';
SQL

# ---------------------------------------------------------------------------
# X-02 Fixture: Crew-role member must NOT be able to write org tables
#
# Table ownership contract: org tables are management-app-owned; the crew app
# is read-only. A crew-role membership must not satisfy any org_events write
# policy ("Managers can insert org events").
# ---------------------------------------------------------------------------
echo "==> Running X-02 fixture (crew member cannot write org_events)..."

run_fixture "X-02" X02_OK "crew blocked from writing org_events" <<'SQL'
DO $$
DECLARE
  v_manager_id UUID := gen_random_uuid();
  v_crew_id    UUID := gen_random_uuid();
  v_org_id     UUID;
  v_vessel_id  UUID;
  v_insert_ok  BOOLEAN := false;
BEGIN
  INSERT INTO auth.users (id, email, encrypted_password, email_confirmed_at, created_at, updated_at, raw_app_meta_data, raw_user_meta_data, aud, role)
  VALUES
    (v_manager_id, 'x02-manager-test@example.com', 'x', now(), now(), now(), '{}', '{}', 'authenticated', 'authenticated'),
    (v_crew_id,    'x02-crew-test@example.com',    'x', now(), now(), now(), '{}', '{}', 'authenticated', 'authenticated')
  ON CONFLICT (id) DO NOTHING;

  INSERT INTO organizations (id, name, created_by)
  VALUES (gen_random_uuid(), 'X02 Test Org', v_manager_id) RETURNING id INTO v_org_id;
  INSERT INTO org_memberships (org_id, user_id, role, accepted_at)
  VALUES (v_org_id, v_manager_id, 'manager', now()),
         (v_org_id, v_crew_id, 'crew', now());
  INSERT INTO vessels (id, org_id, name)
  VALUES (gen_random_uuid(), v_org_id, 'X02 Vessel') RETURNING id INTO v_vessel_id;

  -- Crew context: attempt to INSERT an org event — must be rejected by RLS
  PERFORM set_config('request.jwt.claims', json_build_object('sub', v_crew_id::text)::text, true);
  PERFORM set_config('role', 'authenticated', true);
  BEGIN
    INSERT INTO org_events (vessel_id, event_type, title, start_date, end_date, created_by)
    VALUES (v_vessel_id, 'test', 'X02 Illegal Event', CURRENT_DATE, CURRENT_DATE + 1, v_crew_id);
    v_insert_ok := true;
  EXCEPTION
    WHEN insufficient_privilege THEN v_insert_ok := false;
  END;

  PERFORM set_config('role', 'postgres', true);
  DELETE FROM org_events WHERE vessel_id = v_vessel_id;
  DELETE FROM vessels WHERE id = v_vessel_id;
  DELETE FROM org_memberships WHERE org_id = v_org_id;
  DELETE FROM organizations WHERE id = v_org_id;
  DELETE FROM auth.users WHERE id IN (v_manager_id, v_crew_id);

  IF v_insert_ok THEN
    RAISE EXCEPTION 'X-02 FIXTURE FAILED: a crew-role member inserted into org_events. Org-table write policies are broken.';
  END IF;
  RAISE NOTICE 'X-02 PASSED: crew member blocked from writing org_events';
END $$;
SELECT 'X02_OK';
SQL

# ---------------------------------------------------------------------------
# X-03 Fixture: Ack integrity — only the member can record their own acks
#
# The ack loop's trust value depends on acks being unfakeable: the crew member
# records delivery/acknowledgement on their OWN rotations only; managers have
# read-only access; another crew member can't touch them.
# ---------------------------------------------------------------------------
echo "==> Running X-03 fixture (ack integrity: member-only writes)..."

run_fixture "X-03" X03_OK "ack writes are member-only" <<'SQL'
DO $$
DECLARE
  v_manager_id  UUID := gen_random_uuid();
  v_crew_a_id   UUID := gen_random_uuid();
  v_crew_b_id   UUID := gen_random_uuid();
  v_org_id      UUID;
  v_vessel_id   UUID;
  v_position_id UUID;
  v_rotation_id UUID;
  v_own_id      UUID;
  v_ok          BOOLEAN;
  v_count       INT;
BEGIN
  INSERT INTO auth.users (id, email, encrypted_password, email_confirmed_at, created_at, updated_at, raw_app_meta_data, raw_user_meta_data, aud, role)
  VALUES
    (v_manager_id, 'x03-manager-test@example.com', 'x', now(), now(), now(), '{}', '{}', 'authenticated', 'authenticated'),
    (v_crew_a_id,  'x03-crew-a-test@example.com',  'x', now(), now(), now(), '{}', '{}', 'authenticated', 'authenticated'),
    (v_crew_b_id,  'x03-crew-b-test@example.com',  'x', now(), now(), now(), '{}', '{}', 'authenticated', 'authenticated')
  ON CONFLICT (id) DO NOTHING;

  INSERT INTO organizations (id, name, created_by)
  VALUES (gen_random_uuid(), 'X03 Test Org', v_manager_id) RETURNING id INTO v_org_id;
  INSERT INTO org_memberships (org_id, user_id, role, accepted_at)
  VALUES (v_org_id, v_manager_id, 'manager', now()),
         (v_org_id, v_crew_a_id, 'crew', now());
  INSERT INTO vessels (id, org_id, name)
  VALUES (gen_random_uuid(), v_org_id, 'X03 Vessel') RETURNING id INTO v_vessel_id;
  INSERT INTO crew_positions (id, vessel_id, title)
  VALUES (gen_random_uuid(), v_vessel_id, 'X03 Officer') RETURNING id INTO v_position_id;
  INSERT INTO crew_assignments (position_id, user_id, start_date)
  VALUES (v_position_id, v_crew_a_id, CURRENT_DATE - 10);

  -- Manager writes a require-ack rotation for crew A via the real RPC
  PERFORM set_config('request.jwt.claims', json_build_object('sub', v_manager_id::text)::text, true);
  PERFORM set_config('role', 'authenticated', true);
  v_rotation_id := manager_upsert_rotation(
    v_crew_a_id, CURRENT_DATE, CURRENT_DATE + 14, 'onboard', 'crew_a',
    NULL, NULL, NULL, true
  );

  -- (a) Crew A records delivery + acknowledgement on their own rotation — must SUCCEED
  PERFORM set_config('request.jwt.claims', json_build_object('sub', v_crew_a_id::text)::text, true);
  INSERT INTO rotation_acks (rotation_id, user_id, delivered_at, acknowledged_at)
  VALUES (v_rotation_id, v_crew_a_id, now(), now());
  SELECT count(*) INTO v_count FROM rotation_acks WHERE rotation_id = v_rotation_id;
  IF v_count <> 1 THEN
    RAISE EXCEPTION 'X-03 FIXTURE FAILED: crew member could not record their own ack';
  END IF;
  -- Reset as superuser (crew has no DELETE policy — deliberately). Without
  -- this, (b)/(c) would fail on the rotation_id PRIMARY KEY instead of RLS
  -- and the fixture would pass for the wrong reason.
  PERFORM set_config('role', 'postgres', true);
  DELETE FROM rotation_acks WHERE rotation_id = v_rotation_id;
  PERFORM set_config('role', 'authenticated', true);

  -- (b) Manager attempts to fake the ack — must be REJECTED
  PERFORM set_config('request.jwt.claims', json_build_object('sub', v_manager_id::text)::text, true);
  v_ok := false;
  BEGIN
    INSERT INTO rotation_acks (rotation_id, user_id, delivered_at, acknowledged_at)
    VALUES (v_rotation_id, v_crew_a_id, now(), now());
    v_ok := true;
  EXCEPTION WHEN insufficient_privilege THEN v_ok := false;
  END;
  IF v_ok THEN
    RAISE EXCEPTION 'X-03 FIXTURE FAILED: a manager inserted an ack for a crew member — acks are fakeable';
  END IF;

  -- (c) Crew B attempts to ack a rotation that is not theirs — must be REJECTED
  PERFORM set_config('request.jwt.claims', json_build_object('sub', v_crew_b_id::text)::text, true);
  v_ok := false;
  BEGIN
    INSERT INTO rotation_acks (rotation_id, user_id, delivered_at)
    VALUES (v_rotation_id, v_crew_b_id, now());
    v_ok := true;
  EXCEPTION WHEN insufficient_privilege THEN v_ok := false;
  END;
  IF v_ok THEN
    RAISE EXCEPTION 'X-03 FIXTURE FAILED: crew B acked crew A''s rotation — ownership check is broken';
  END IF;

  -- (d) Crew B moves an ack from their own rotation to crew A's — must be REJECTED
  INSERT INTO rotations (user_id, start_date, end_date, rotation_type, crew_member)
  VALUES (v_crew_b_id, CURRENT_DATE, CURRENT_DATE + 14, 'onboard', 'crew_a') RETURNING id INTO v_own_id;
  INSERT INTO rotation_acks (rotation_id, user_id, delivered_at) VALUES (v_own_id, v_crew_b_id, now());
  UPDATE rotation_acks SET acknowledged_at = now() WHERE rotation_id = v_own_id;
  GET DIAGNOSTICS v_count = ROW_COUNT;
  IF v_count <> 1 THEN
    RAISE EXCEPTION 'X-03 FIXTURE FAILED: crew B could not update their own ack';
  END IF;
  v_ok := false;
  BEGIN
    UPDATE rotation_acks SET rotation_id = v_rotation_id WHERE rotation_id = v_own_id;
    v_ok := true;
  EXCEPTION WHEN insufficient_privilege THEN v_ok := false;
  END;
  IF v_ok THEN
    RAISE EXCEPTION 'X-03 FIXTURE FAILED: crew B moved their ack to crew A''s rotation';
  END IF;

  -- Cleanup as superuser (RLS off)
  PERFORM set_config('role', 'postgres', true);
  DELETE FROM rotation_acks WHERE rotation_id = v_rotation_id;
  DELETE FROM rotations WHERE user_id IN (v_crew_a_id, v_crew_b_id);
  DELETE FROM crew_assignments WHERE position_id = v_position_id;
  DELETE FROM crew_positions WHERE id = v_position_id;
  DELETE FROM vessels WHERE id = v_vessel_id;
  DELETE FROM org_memberships WHERE org_id = v_org_id;
  DELETE FROM organizations WHERE id = v_org_id;
  DELETE FROM auth.users WHERE id IN (v_manager_id, v_crew_a_id, v_crew_b_id);

  RAISE NOTICE 'X-03 PASSED: ack writes are member-only';
END $$;
SELECT 'X03_OK';
SQL

# ---------------------------------------------------------------------------
# X-04 Fixture: a save and its Undo are each all-or-nothing, and Undo only
# reverses that save
#
# Undo used to delete whatever IDs the app believed were new, which could be a
# member's whole schedule. Every step commits separately, as separate requests
# would. After each refusal, the schedule must be exactly as it was.
# ---------------------------------------------------------------------------
echo "==> Running X-04 fixture (atomic rotation saves and Undo)..."

run_fixture "X-04" X04_OK "saves and Undo are atomic, and Undo only reverses its own save" <<'SQL'
BEGIN;
CREATE TEMP TABLE x04 (k TEXT PRIMARY KEY, v TEXT);

-- Short names: m1/m2 manage the crew, out manages another org, a/b are paired crew
CREATE FUNCTION pg_temp.id(p TEXT) RETURNS UUID LANGUAGE sql IMMUTABLE AS
$$ SELECT md5('x04-' || p)::uuid $$;

CREATE FUNCTION pg_temp.snap() RETURNS JSONB LANGUAGE sql AS $$
  SELECT COALESCE(jsonb_agg(to_jsonb(r) ORDER BY r.id), '[]') FROM public.rotations r
  WHERE r.user_id IN (pg_temp.id('a'), pg_temp.id('b'), pg_temp.id('c'))
$$;

-- The same, without the two times that a restore sets to now
CREATE FUNCTION pg_temp.content(p JSONB) RETURNS JSONB LANGUAGE sql AS $$
  SELECT COALESCE(jsonb_agg(e - 'updated_at' - 'created_at' ORDER BY e->>'id'), '[]')
  FROM jsonb_array_elements(p) e WHERE e->>'id' <> md5('x04-theirs')::uuid::text
$$;

-- Run one statement as a signed-in user, then switch back
CREATE FUNCTION pg_temp.run_as(p_who TEXT, p_sql TEXT) RETURNS TEXT LANGUAGE plpgsql AS $$
DECLARE v TEXT;
BEGIN
  PERFORM set_config('request.jwt.claims', json_build_object('sub', pg_temp.id(p_who))::text, true);
  PERFORM set_config('role', 'authenticated', true);
  EXECUTE p_sql INTO v;
  PERFORM set_config('role', 'postgres', true);
  RETURN v;
END $$;

CREATE FUNCTION pg_temp.ok(p_label TEXT, p_pass BOOLEAN) RETURNS VOID LANGUAGE plpgsql AS $$
BEGIN
  IF p_pass IS NOT TRUE THEN RAISE EXCEPTION 'X-04 FIXTURE FAILED: %', p_label; END IF;
END $$;

-- The call must fail with this SQLSTATE and message, and change nothing
CREATE FUNCTION pg_temp.refused(p_label TEXT, p_who TEXT, p_sql TEXT, p_state TEXT, p_message TEXT)
RETURNS VOID LANGUAGE plpgsql AS $$
DECLARE
  v_before JSONB := pg_temp.snap();
  v_state TEXT; v_message TEXT;
BEGIN
  BEGIN
    PERFORM pg_temp.run_as(p_who, p_sql);
  EXCEPTION WHEN OTHERS THEN v_state := SQLSTATE; v_message := SQLERRM;
  END;
  IF v_state IS NULL THEN RAISE EXCEPTION 'X-04 FIXTURE FAILED: % was allowed', p_label; END IF;
  IF v_state <> p_state OR v_message NOT ILIKE '%' || p_message || '%' THEN
    RAISE EXCEPTION 'X-04 FIXTURE FAILED: % gave the wrong error: % %', p_label, v_state, v_message;
  END IF;
  PERFORM pg_temp.ok(p_label || ' changed the schedule', pg_temp.snap() = v_before);
END $$;

CREATE FUNCTION pg_temp.row_json(p_who TEXT, p_start DATE, p_end DATE, p_type TEXT) RETURNS JSONB
LANGUAGE sql AS $$
  SELECT jsonb_build_object('user_id', pg_temp.id(p_who), 'start_date', p_start, 'end_date', p_end,
                            'rotation_type', p_type, 'crew_member', 'crew_a')
$$;

CREATE FUNCTION pg_temp.save_sql(p_creates JSONB, p_deletes UUID[] DEFAULT '{}', p_ack BOOLEAN DEFAULT false)
RETURNS TEXT LANGUAGE sql AS $$
  SELECT format('SELECT public.manager_apply_rotation_batch(%L::jsonb, %L::uuid[], %L::boolean)', p_creates, p_deletes, p_ack)
$$;

-- Save as m1 and remember the batch ID
CREATE FUNCTION pg_temp.save(p_key TEXT, p_creates JSONB, p_deletes UUID[] DEFAULT '{}', p_ack BOOLEAN DEFAULT false)
RETURNS JSONB LANGUAGE plpgsql AS $$
DECLARE v JSONB := pg_temp.run_as('m1', pg_temp.save_sql(p_creates, p_deletes, p_ack))::jsonb;
BEGIN
  INSERT INTO x04 VALUES (p_key, v->>'batch_id');
  RETURN v;
END $$;

CREATE FUNCTION pg_temp.undo_sql(p_key TEXT) RETURNS TEXT LANGUAGE sql AS $$
  SELECT format('SELECT public.manager_undo_rotation_batch(%L::uuid)', (SELECT v FROM x04 WHERE k = p_key))
$$;

INSERT INTO auth.users (id, email, encrypted_password, email_confirmed_at, created_at, updated_at, raw_app_meta_data, raw_user_meta_data, aud, role)
SELECT pg_temp.id(n), 'x04-' || n || '-test@example.com', 'x', now(), now(), now(), '{}', '{}', 'authenticated', 'authenticated'
FROM unnest(ARRAY['m1','m2','out','a','b','c']) n;
INSERT INTO organizations (id, name, created_by) VALUES
  (pg_temp.id('org'), 'X04 Org', pg_temp.id('m1')), (pg_temp.id('org2'), 'X04 Other Org', pg_temp.id('out'));
INSERT INTO org_memberships (org_id, user_id, role, accepted_at) VALUES
  (pg_temp.id('org'), pg_temp.id('m1'), 'manager', now()),
  (pg_temp.id('org'), pg_temp.id('m2'), 'manager', now()),
  (pg_temp.id('org2'), pg_temp.id('out'), 'manager', now()),
  (pg_temp.id('org'), pg_temp.id('a'), 'crew', now()),
  (pg_temp.id('org'), pg_temp.id('b'), 'crew', now()),
  (pg_temp.id('org2'), pg_temp.id('c'), 'crew', now());
INSERT INTO vessels (id, org_id, name) VALUES
  (pg_temp.id('v'), pg_temp.id('org'), 'X04 Vessel'), (pg_temp.id('v2'), pg_temp.id('org2'), 'X04 Other Vessel');
INSERT INTO crew_positions (id, vessel_id, title) VALUES
  (pg_temp.id('pa'), pg_temp.id('v'), 'X04 A'), (pg_temp.id('pb'), pg_temp.id('v'), 'X04 B'),
  (pg_temp.id('pc'), pg_temp.id('v2'), 'X04 C');
UPDATE crew_positions SET rotation_pair_id = pg_temp.id('pb') WHERE id = pg_temp.id('pa');
UPDATE crew_positions SET rotation_pair_id = pg_temp.id('pa') WHERE id = pg_temp.id('pb');
INSERT INTO crew_assignments (position_id, user_id, start_date) VALUES
  (pg_temp.id('pa'), pg_temp.id('a'), CURRENT_DATE - 10),
  (pg_temp.id('pb'), pg_temp.id('b'), CURRENT_DATE - 10),
  (pg_temp.id('pc'), pg_temp.id('c'), CURRENT_DATE - 10);

-- The existing schedule. The audit trigger needs a signed-in actor.
SELECT set_config('request.jwt.claims', json_build_object('sub', pg_temp.id('a'))::text, true);
INSERT INTO rotations (id, user_id, start_date, end_date, rotation_type, crew_member, notes, location,
                       timezone, created_via, locked, requires_ack, created_at, updated_at) VALUES
  (pg_temp.id('r1'), pg_temp.id('a'), '2030-01-01', '2030-01-28', 'onboard', 'crew_b', 'Spare passport', 'Palma',
   'Europe/Madrid', 'crew', false, true, '2029-01-01', '2029-01-02'),
  (pg_temp.id('r2'), pg_temp.id('a'), '2030-03-01', '2030-03-28', 'onboard', 'crew_a', NULL, NULL,
   'UTC', 'manager', true, false, '2029-01-01', '2029-01-01'),
  (pg_temp.id('r3'), pg_temp.id('a'), '2030-03-20', '2030-04-10', 'off', 'crew_a', NULL, NULL,
   'UTC', 'crew', false, false, '2029-01-01', '2029-01-01'),
  (pg_temp.id('r4'), pg_temp.id('a'), '2030-05-01', '2030-05-10', 'onboard', 'crew_a', NULL, NULL,
   'UTC', 'crew', false, false, '2029-01-01', '2029-01-01'),
  (pg_temp.id('rb'), pg_temp.id('b'), '2030-01-10', '2030-01-12', 'onboard', 'crew_a', NULL, NULL,
   'UTC', 'crew', false, false, '2029-01-01', '2029-01-01'),
  (pg_temp.id('rc'), pg_temp.id('c'), '2030-01-01', '2030-01-28', 'onboard', 'crew_a', NULL, NULL,
   'UTC', 'crew', false, false, '2029-01-01', '2029-01-01'),
  (pg_temp.id('m1'), pg_temp.id('a'), '2031-01-01', '2031-01-10', 'off', 'crew_a', NULL, NULL,
   'UTC', NULL, NULL, false, '2029-01-01', '2029-01-01'),
  (pg_temp.id('m2'), pg_temp.id('a'), '2031-01-11', '2031-01-20', 'travel', 'crew_b', 'n2', 'l2',
   'UTC', 'manager', false, true, '2029-01-02', '2029-01-01'),
  (pg_temp.id('m3'), pg_temp.id('a'), '2031-01-21', '2031-01-30', 'off', 'crew_a', NULL, NULL,
   'UTC', 'crew', false, false, '2029-01-03', '2029-01-01'),
  (pg_temp.id('m4'), pg_temp.id('a'), '2031-01-31', '2031-02-09', 'off', 'crew_a', NULL, NULL,
   'UTC', 'crew', false, false, '2029-01-03', '2029-01-01');
UPDATE rotations SET is_projected = true WHERE id = pg_temp.id('m1');
INSERT INTO x04 VALUES ('start', pg_temp.snap()::text);
COMMIT;

-- ── Saves that must be refused and change nothing ───────────────────────────
BEGIN;
SELECT pg_temp.refused('a save by another org''s manager', 'out',
  pg_temp.save_sql(jsonb_build_array(pg_temp.row_json('a', '2030-06-01', '2030-06-05', 'off'))), 'P0001', 'Not authorized');
SELECT pg_temp.refused('a save by the crew member', 'a',
  pg_temp.save_sql(jsonb_build_array(pg_temp.row_json('a', '2030-06-01', '2030-06-05', 'off'))), 'P0001', 'Not authorized');
SELECT pg_temp.refused('a save that also deletes another org''s row', 'm1',
  pg_temp.save_sql(jsonb_build_array(pg_temp.row_json('a', '2030-06-01', '2030-06-05', 'off')), ARRAY[pg_temp.id('rc')]),
  'P0001', 'Not authorized');
SELECT pg_temp.refused('a save with one member from another org', 'm1',
  pg_temp.save_sql(jsonb_build_array(pg_temp.row_json('a', '2030-06-01', '2030-06-05', 'off'),
                                     pg_temp.row_json('c', '2030-06-01', '2030-06-05', 'off'))), 'P0001', 'Not authorized');
SELECT pg_temp.refused('a row with no member', 'm1',
  pg_temp.save_sql(jsonb_build_array(pg_temp.row_json('a', '2030-06-01', '2030-06-05', 'off') - 'user_id')),
  'P0001', 'Not authorized');
SELECT pg_temp.refused('deleting a locked row', 'm1',
  pg_temp.save_sql('[]', ARRAY[pg_temp.id('r4'), pg_temp.id('r2')]), 'P0001', 'locked');
SELECT pg_temp.refused('replacing a missing row', 'm1',
  pg_temp.save_sql('[]', ARRAY[pg_temp.id('r4'), pg_temp.id('gone')]), 'RT409', 'schedule has changed');
SELECT pg_temp.refused('a later row over a locked row', 'm1',
  pg_temp.save_sql(jsonb_build_array(pg_temp.row_json('a', '2030-06-01', '2030-06-05', 'off'),
                                     pg_temp.row_json('a', '2030-03-02', '2030-03-03', 'off')), ARRAY[pg_temp.id('r4')]),
  'P0001', 'overlaps locked');
SELECT pg_temp.refused('both partners onboard in one plan', 'm1',
  pg_temp.save_sql(jsonb_build_array(pg_temp.row_json('a', '2030-06-01', '2030-06-05', 'onboard'),
                                     pg_temp.row_json('b', '2030-06-05', '2030-06-09', 'onboard'))), 'P0001', 'Partner-pair overlap');
SELECT pg_temp.refused('dates the wrong way round', 'm1',
  pg_temp.save_sql(jsonb_build_array(pg_temp.row_json('a', '2030-06-05', '2030-06-01', 'off'))), 'P0001', 'Invalid date range');
SELECT pg_temp.refused('an empty save', 'm1', pg_temp.save_sql('[]'), 'P0001', 'Nothing to save');
SELECT pg_temp.refused('an unknown rotation type', 'm1',
  pg_temp.save_sql(jsonb_build_array(pg_temp.row_json('a', '2030-06-01', '2030-06-05', 'holiday'))), '23514', 'check constraint');
SELECT pg_temp.refused('an unknown crew slot', 'm1',
  pg_temp.save_sql(jsonb_build_array(pg_temp.row_json('a', '2030-06-01', '2030-06-05', 'off') || '{"crew_member":"crew_c"}')), '23514', 'check constraint');
SELECT pg_temp.refused('an impossible date', 'm1',
  pg_temp.save_sql(jsonb_build_array(pg_temp.row_json('a', '2030-06-01', '2030-06-05', 'off') || '{"start_date":"2030-02-30"}')), '22008', 'out of range');
SELECT pg_temp.refused('an empty id in the delete list', 'm1',
  pg_temp.save_sql(jsonb_build_array(pg_temp.row_json('a', '2030-06-01', '2030-06-05', 'off')), ARRAY[NULL::uuid]),
  'RT409', 'schedule has changed');
SELECT pg_temp.refused('a row ending on a locked row''s first day', 'm1',
  pg_temp.save_sql(jsonb_build_array(pg_temp.row_json('a', '2030-02-25', '2030-03-01', 'off'))), 'P0001', 'overlaps locked');
SELECT pg_temp.refused('a row starting on a locked row''s last day', 'm1',
  pg_temp.save_sql(jsonb_build_array(pg_temp.row_json('a', '2030-03-28', '2030-03-30', 'off'))), 'P0001', 'overlaps locked');
SELECT pg_temp.refused('a manager writing to the audit log', 'm1',
  format($q$INSERT INTO public.rotation_audit (rotation_id, user_id, actor_id, actor_role, action, batch_id)
           VALUES (gen_random_uuid(), %L, %L, 'manager', 'DELETE', gen_random_uuid())$q$, pg_temp.id('a'), pg_temp.id('m1')),
  '42501', 'row-level security');
COMMIT;

-- Both functions run as their owner, so callers mustn't be able to change where they look up tables
SELECT pg_temp.ok('both batch functions fix their search_path',
  (SELECT count(*) = 2 FROM pg_proc WHERE pronamespace = 'public'::regnamespace
      AND proname IN ('manager_apply_rotation_batch', 'manager_undo_rotation_batch')
      AND prosecdef AND 'search_path=public' = ANY(proconfig)));

-- ── Saves that must be allowed (rolled back afterwards) ─────────────────────
BEGIN;
SELECT pg_temp.save('ok1', jsonb_build_array(
  pg_temp.row_json('b', '2030-03-01', '2030-03-03', 'off'),       -- only a is locked then
  pg_temp.row_json('b', '2032-01-01', '2032-01-05', 'off'),
  pg_temp.row_json('a', '2032-01-03', '2032-01-08', 'onboard'),   -- the partner is off
  pg_temp.row_json('b', '2032-01-03', '2032-01-08', 'travel'))); -- only onboard clashes
UPDATE crew_assignments SET end_date = CURRENT_DATE - 1 WHERE user_id = pg_temp.id('b');
SELECT pg_temp.save('ok2', jsonb_build_array(
  pg_temp.row_json('a', '2030-01-10', '2030-01-12', 'onboard'))); -- the partner has left
ROLLBACK;

-- ── A row that appears while the save is checking permissions ───────────────
-- Stands in for another session committing the row at that moment: the manager
-- check adds another org's row just after the save has locked the ids it listed.
-- It must not be deleted, because nobody checked or locked it. All rolled back.
BEGIN;
ALTER FUNCTION public.is_manager_of_user(UUID) RENAME TO x04_real_manager_check;
CREATE FUNCTION public.is_manager_of_user(p_target_user_id UUID) RETURNS BOOLEAN
LANGUAGE plpgsql SECURITY DEFINER VOLATILE SET search_path = public AS $$
BEGIN
  INSERT INTO rotations (id, user_id, start_date, end_date, rotation_type, crew_member)
  VALUES (md5('x04-late')::uuid, md5('x04-c')::uuid, '2030-08-01', '2030-08-02', 'off', 'crew_a')
  ON CONFLICT (id) DO NOTHING;
  RETURN x04_real_manager_check(p_target_user_id);
END $$;
GRANT EXECUTE ON FUNCTION public.is_manager_of_user(UUID) TO authenticated;
SELECT pg_temp.refused('deleting a row that appeared after the permission check', 'm1',
  pg_temp.save_sql(jsonb_build_array(pg_temp.row_json('a', '2030-06-01', '2030-06-05', 'off')), ARRAY[pg_temp.id('late')]),
  'RT409', 'schedule has changed');
ROLLBACK;

-- ── A save for both members that also replaces a row ────────────────────────
BEGIN;
DO $$
DECLARE
  v JSONB := pg_temp.save('s1', jsonb_build_array(
    pg_temp.row_json('a', '2030-01-01', '2030-01-05', 'travel') || '{"notes":"n","location":"l"}',
    pg_temp.row_json('b', '2030-07-01', '2030-07-05', 'onboard')), ARRAY[pg_temp.id('r1'), pg_temp.id('r1')], true);
BEGIN
  PERFORM pg_temp.ok('the result counts', (v->>'created')::int = 2 AND (v->>'deleted')::int = 1);
  PERFORM pg_temp.ok('the replaced row is gone', NOT EXISTS (SELECT 1 FROM rotations WHERE id = pg_temp.id('r1')));
  PERFORM pg_temp.ok('the new rows', (SELECT count(*) = 2 AND bool_and(created_via = 'manager' AND requires_ack AND NOT locked)
    FROM rotations r JOIN rotation_audit au ON au.rotation_id = r.id AND au.batch_id = (v->>'batch_id')::uuid));
  PERFORM pg_temp.ok('notes and location are saved', EXISTS (SELECT 1 FROM rotations
    WHERE user_id = pg_temp.id('a') AND start_date = '2030-01-01' AND notes = 'n' AND location = 'l'));
  PERFORM pg_temp.ok('three audit rows are in the batch',
    (SELECT count(*) = 3 FROM rotation_audit WHERE batch_id = (v->>'batch_id')::uuid AND actor_id = pg_temp.id('m1')));
  -- A later write in the same transaction must not join the batch
  PERFORM pg_temp.run_as('m1', format('SELECT public.manager_set_rotation_lock(%L, true)', pg_temp.id('r4')));
  PERFORM pg_temp.run_as('m1', format('SELECT public.manager_set_rotation_lock(%L, false)', pg_temp.id('r4')));
  PERFORM pg_temp.ok('later writes are outside the batch',
    (SELECT count(*) = 3 FROM rotation_audit WHERE batch_id = (v->>'batch_id')::uuid));
END $$;
COMMIT;

-- Someone else adds a row between the save and the Undo
BEGIN;
SELECT set_config('request.jwt.claims', json_build_object('sub', pg_temp.id('a'))::text, true);
INSERT INTO rotations (id, user_id, start_date, end_date, rotation_type, crew_member)
VALUES (pg_temp.id('theirs'), pg_temp.id('a'), '2030-09-01', '2030-09-07', 'off', 'crew_a');
COMMIT;

BEGIN;
SELECT pg_temp.refused('Undo by another manager', 'm2', pg_temp.undo_sql('s1'), 'RT409', 'can''t be undone');
SELECT pg_temp.refused('Undo by another org''s manager', 'out', pg_temp.undo_sql('s1'), 'RT409', 'can''t be undone');
SELECT pg_temp.refused('Undo by the crew member', 'a', pg_temp.undo_sql('s1'), 'RT409', 'can''t be undone');
SELECT pg_temp.refused('Undo of an unknown batch', 'm1',
  'SELECT public.manager_undo_rotation_batch(gen_random_uuid())', 'RT409', 'can''t be undone');
SELECT pg_temp.refused('Undo with no batch', 'm1',
  'SELECT public.manager_undo_rotation_batch(NULL)', 'RT409', 'can''t be undone');
-- They made the save, but no longer manage one of the members
UPDATE crew_assignments SET end_date = CURRENT_DATE - 1 WHERE user_id = pg_temp.id('b');
SELECT pg_temp.refused('Undo after one member has left', 'm1', pg_temp.undo_sql('s1'), 'P0001', 'Not authorized');
UPDATE crew_assignments SET end_date = NULL WHERE user_id = pg_temp.id('b');
COMMIT;

BEGIN;
DO $$
BEGIN
  -- r1 already overlapped the partner's onboard row, so that must not block Undo
  PERFORM pg_temp.run_as('m1', pg_temp.undo_sql('s1'));
  PERFORM pg_temp.ok('Undo restores every original exactly and keeps the row added since',
    pg_temp.content(pg_temp.snap()) = pg_temp.content((SELECT v::jsonb FROM x04 WHERE k = 'start'))
    AND EXISTS (SELECT 1 FROM rotations WHERE id = pg_temp.id('theirs')));
  -- Crew devices skip rows updated before their copy or created before their last reset
  PERFORM pg_temp.ok('the restored row looks new to crew devices',
    (SELECT updated_at = now() AND created_at = now() FROM rotations WHERE id = pg_temp.id('r1')));
  PERFORM pg_temp.ok('rows outside the save keep their times',
    (SELECT created_at = '2029-01-01' AND updated_at = '2029-01-01' FROM rotations WHERE id = pg_temp.id('r3')));
END $$;
COMMIT;

BEGIN;
SELECT pg_temp.refused('a second Undo', 'm1', pg_temp.undo_sql('s1'), 'RT409', 'can''t be undone');
COMMIT;

-- ── Saves that remove several rows, or only one member's rows ───────────────
BEGIN;
SELECT pg_temp.save('many', jsonb_build_array(pg_temp.row_json('a', '2031-01-01', '2031-02-09', 'handover')),
  ARRAY[pg_temp.id('m3'), pg_temp.id('m1'), pg_temp.id('m4'), pg_temp.id('m2')]);
COMMIT;
BEGIN;
SELECT pg_temp.run_as('m1', pg_temp.undo_sql('many'));
SELECT pg_temp.ok('Undo restores all four rows exactly',
  pg_temp.content(pg_temp.snap()) = pg_temp.content((SELECT v::jsonb FROM x04 WHERE k = 'start')));
-- Paint removes the oldest label, and crew's Clear Last removes rows created together
SELECT pg_temp.ok('restored rows look new but keep their order and groups',
  (SELECT array_agg(created_at - now() ORDER BY start_date) =
            ARRAY[interval '0', interval '1 ms', interval '2 ms', interval '2 ms']
          AND bool_and(updated_at = now())
     FROM rotations WHERE id IN (pg_temp.id('m1'), pg_temp.id('m2'), pg_temp.id('m3'), pg_temp.id('m4'))));
COMMIT;

BEGIN;
SELECT pg_temp.save('left', '[]', ARRAY[pg_temp.id('rb')]);
UPDATE crew_assignments SET end_date = CURRENT_DATE - 1 WHERE user_id = pg_temp.id('b');
SELECT pg_temp.refused('Undo after a member whose row was only deleted has left', 'm1',
  pg_temp.undo_sql('left'), 'P0001', 'Not authorized');
UPDATE crew_assignments SET end_date = NULL WHERE user_id = pg_temp.id('b');
SELECT pg_temp.run_as('m1', pg_temp.undo_sql('left'));
COMMIT;

-- r1 and rb are partners' onboard rows that already overlapped. Restoring one
-- must not look like a new clash when the other is restored.
BEGIN;
SELECT pg_temp.save('pair', '[]', ARRAY[pg_temp.id('r1'), pg_temp.id('rb')]);
COMMIT;
-- Real clashes still block it (both rolled back)
BEGIN;
SELECT pg_temp.save('pairnew', jsonb_build_array(pg_temp.row_json('b', '2030-01-20', '2030-01-22', 'onboard')));
SELECT pg_temp.refused('Undo of both rows when the partner has gone onboard since', 'm1',
  pg_temp.undo_sql('pair'), 'RT409', 'onboard days');
ROLLBACK;
BEGIN;
SELECT pg_temp.save('pairlock', jsonb_build_array(pg_temp.row_json('a', '2030-01-20', '2030-01-22', 'off')));
SELECT pg_temp.run_as('m1', format('SELECT public.manager_set_rotation_lock(%L, true)',
  (SELECT id FROM rotations WHERE user_id = pg_temp.id('a') AND start_date = '2030-01-20')));
SELECT pg_temp.refused('Undo of both rows over a row locked since', 'm1',
  pg_temp.undo_sql('pair'), 'RT409', 'locked rotation');
ROLLBACK;
BEGIN;
SELECT pg_temp.run_as('m1', pg_temp.undo_sql('pair'));
SELECT pg_temp.ok('Undo restores both partners'' overlapping rows',
  pg_temp.content(pg_temp.snap()) = pg_temp.content((SELECT v::jsonb FROM x04 WHERE k = 'start')));
COMMIT;

-- ── A newer save replaced this save's row ───────────────────────────────────
BEGIN;
SELECT pg_temp.save('older', jsonb_build_array(pg_temp.row_json('a', '2031-06-01', '2031-06-05', 'off')));
COMMIT;
BEGIN;
SELECT pg_temp.save('newer', '[]', ARRAY(SELECT id FROM rotations WHERE user_id = pg_temp.id('a') AND start_date = '2031-06-01'));
COMMIT;
BEGIN;
SELECT pg_temp.refused('Undo of the older save first', 'm1', pg_temp.undo_sql('older'), 'RT409', 'can''t be undone');
SELECT pg_temp.run_as('m1', pg_temp.undo_sql('newer'));
-- Its row is back, but it has been deleted and restored since, so it still counts as changed
SELECT pg_temp.refused('Undo of the older save after undoing the newer one', 'm1',
  pg_temp.undo_sql('older'), 'RT409', 'can''t be undone');
COMMIT;

-- ── A save that only deletes: Undo must not bring the row back twice ────────
BEGIN;
SELECT pg_temp.save('erase', '[]', ARRAY[pg_temp.id('r4')]);
COMMIT;
BEGIN;
SELECT pg_temp.run_as('m1', pg_temp.undo_sql('erase'));
SELECT pg_temp.ok('an erased row comes back', EXISTS (SELECT 1 FROM rotations WHERE id = pg_temp.id('r4')));
COMMIT;
BEGIN;
SELECT pg_temp.refused('a second Undo of an erase', 'm1', pg_temp.undo_sql('erase'), 'RT409', 'can''t be undone');
COMMIT;
BEGIN;
SELECT pg_temp.run_as('m1', format('SELECT public.manager_delete_rotation(%L)', pg_temp.id('r4')));
-- A transaction that started before the save but wrote after it has an earlier
-- created_at. Only seq shows the real order.
UPDATE rotation_audit SET created_at = '2020-01-01'
 WHERE rotation_id = pg_temp.id('r4') AND batch_id IS NULL;
COMMIT;
BEGIN;
SELECT pg_temp.refused('an old Undo after the row was deleted again', 'm1', pg_temp.undo_sql('erase'), 'RT409', 'can''t be undone');
COMMIT;

-- ── Rows changed since the save ─────────────────────────────────────────────
BEGIN;
SELECT pg_temp.save('edited', jsonb_build_array(
  pg_temp.row_json('a', '2030-10-01', '2030-10-05', 'off'), pg_temp.row_json('a', '2030-10-06', '2030-10-09', 'off')));
COMMIT;
BEGIN;
SELECT pg_temp.run_as('m1', format('SELECT public.manager_set_rotation_lock(%L, true)',
  (SELECT id FROM rotations WHERE user_id = pg_temp.id('a') AND start_date = '2030-10-06')));
COMMIT;
BEGIN;
SELECT pg_temp.refused('Undo of a row locked since', 'm1', pg_temp.undo_sql('edited'), 'RT409', 'can''t be undone');
COMMIT;
BEGIN;
SELECT pg_temp.run_as('m2', format('SELECT public.manager_set_rotation_lock(%L, false)',
  (SELECT id FROM rotations WHERE user_id = pg_temp.id('a') AND start_date = '2030-10-06')));
COMMIT;
BEGIN;
SELECT pg_temp.refused('Undo of a row someone changed, even though it''s unlocked', 'm1',
  pg_temp.undo_sql('edited'), 'RT409', 'can''t be undone');
COMMIT;

BEGIN;
SELECT pg_temp.save('removed', jsonb_build_array(
  pg_temp.row_json('a', '2030-11-01', '2030-11-05', 'off'), pg_temp.row_json('a', '2030-11-06', '2030-11-09', 'off')));
COMMIT;
BEGIN;
SELECT pg_temp.run_as('m2', format('SELECT public.manager_delete_rotation(%L)',
  (SELECT id FROM rotations WHERE user_id = pg_temp.id('a') AND start_date = '2030-11-06')));
COMMIT;
BEGIN;
SELECT pg_temp.refused('Undo when a new row has been removed since', 'm1', pg_temp.undo_sql('removed'), 'RT409', 'can''t be undone');
COMMIT;

-- ── Something new is where the old row was ──────────────────────────────────
-- r3 already overlapped the locked r2, so that alone must not block Undo
BEGIN;
SELECT pg_temp.save('gap', '[]', ARRAY[pg_temp.id('r3')]);
COMMIT;
BEGIN;
SELECT pg_temp.run_as('m1', pg_temp.undo_sql('gap'));
SELECT pg_temp.ok('an existing locked overlap doesn''t block Undo', EXISTS (SELECT 1 FROM rotations WHERE id = pg_temp.id('r3')));
COMMIT;

BEGIN;
SELECT pg_temp.save('gap2', '[]', ARRAY[pg_temp.id('r3')]);
COMMIT;
BEGIN;
-- Another member's locked days don't matter (rolled back)
SELECT pg_temp.save('otherlock', jsonb_build_array(pg_temp.row_json('b', '2030-04-01', '2030-04-02', 'off')));
SELECT pg_temp.run_as('m1', format('SELECT public.manager_set_rotation_lock(%L, true)',
  (SELECT id FROM rotations WHERE user_id = pg_temp.id('b') AND start_date = '2030-04-01')));
SELECT pg_temp.run_as('m1', pg_temp.undo_sql('gap2'));
ROLLBACK;
BEGIN;
-- Overlaps only r3's last day
SELECT pg_temp.save('newlock', jsonb_build_array(pg_temp.row_json('a', '2030-04-10', '2030-04-12', 'off')));
SELECT pg_temp.run_as('m1', format('SELECT public.manager_set_rotation_lock(%L, true)',
  (SELECT id FROM rotations WHERE user_id = pg_temp.id('a') AND start_date = '2030-04-10')));
COMMIT;
BEGIN;
SELECT pg_temp.refused('Undo over a row locked since', 'm1', pg_temp.undo_sql('gap2'), 'RT409', 'can''t be undone');
COMMIT;

BEGIN;
SELECT pg_temp.save('gap3', '[]', ARRAY[pg_temp.id('r1')]);
COMMIT;
BEGIN;
-- Only onboard days clash, so a partner who's off doesn't matter (rolled back)
SELECT pg_temp.save('partneroff', jsonb_build_array(pg_temp.row_json('b', '2030-01-20', '2030-01-22', 'off')));
SELECT pg_temp.run_as('m1', pg_temp.undo_sql('gap3'));
ROLLBACK;
BEGIN;
SELECT pg_temp.save('partner', jsonb_build_array(pg_temp.row_json('b', '2030-01-20', '2030-01-22', 'onboard')));
COMMIT;
BEGIN;
SELECT pg_temp.refused('Undo when the partner has gone onboard since', 'm1', pg_temp.undo_sql('gap3'), 'RT409', 'can''t be undone');
COMMIT;

-- ── Grants, then cleanup ────────────────────────────────────────────────────
BEGIN;
SELECT pg_temp.ok('only signed-in users and the service role can call ' || f,
  NOT has_function_privilege('anon', f, 'EXECUTE') AND has_function_privilege('authenticated', f, 'EXECUTE')
  AND has_function_privilege('service_role', f, 'EXECUTE'))
FROM unnest(ARRAY['public.manager_apply_rotation_batch(jsonb,uuid[],boolean)',
                  'public.manager_undo_rotation_batch(uuid)']) f;
SELECT pg_temp.ok('signed-in users still can''t call the audit trigger function',
  NOT has_function_privilege('authenticated', 'public.audit_rotation_write()', 'EXECUTE'));

SELECT set_config('request.jwt.claims', json_build_object('sub', pg_temp.id('m1'))::text, true);
DELETE FROM rotations WHERE user_id IN (pg_temp.id('a'), pg_temp.id('b'), pg_temp.id('c'));
DELETE FROM rotation_audit WHERE user_id IN (pg_temp.id('a'), pg_temp.id('b'), pg_temp.id('c'));
DELETE FROM crew_assignments WHERE user_id IN (pg_temp.id('a'), pg_temp.id('b'), pg_temp.id('c'));
UPDATE crew_positions SET rotation_pair_id = NULL WHERE vessel_id = pg_temp.id('v');
DELETE FROM crew_positions WHERE vessel_id IN (pg_temp.id('v'), pg_temp.id('v2'));
DELETE FROM vessels WHERE id IN (pg_temp.id('v'), pg_temp.id('v2'));
DELETE FROM org_memberships WHERE org_id IN (pg_temp.id('org'), pg_temp.id('org2'));
DELETE FROM organizations WHERE id IN (pg_temp.id('org'), pg_temp.id('org2'));
DELETE FROM auth.users WHERE id IN (SELECT pg_temp.id(n) FROM unnest(ARRAY['m1','m2','out','a','b','c']) n);
COMMIT;
SELECT 'X04_OK';
SQL

# ---------------------------------------------------------------------------
# X-05 Fixture: locked rows and days a manager scheduled are the manager's (031)
#
# Only managers lock and unlock, through the manager functions. While someone has a
# current role with a manager, they and their partner can't change or delete a locked
# row or a manager-made row, and nobody can create either directly. Their direct
# writes keep the server's copy or are skipped, without an error, so installed apps
# don't retry the same upload forever. Managers unlock before editing or deleting
# (RT423). Once nobody manages the person, those rows are theirs. Also checks 031's
# one-off clean-ups on the rows added before it. Every case runs and is reported.
# ---------------------------------------------------------------------------
echo "==> Running X-05 fixture (locked and manager-made rotations)..."

run_fixture "X-05" X05_OK "locked and manager-made rows are the manager's" <<'SQL'
BEGIN;
CREATE TEMP TABLE x05_failed (ord SERIAL, label TEXT, detail TEXT);

-- c is crew with a manager (m, who is also aboard), p is c's partner, e's role has ended,
-- m3 manages another organisation, q hasn't accepted, o's organisation has no accepted manager.
-- Names must differ from the rows added before 031 (m0, c0, lockin, piece and so on).
CREATE FUNCTION pg_temp.id(p TEXT) RETURNS UUID LANGUAGE sql IMMUTABLE AS
$$ SELECT md5('x05-' || p)::uuid $$;

CREATE FUNCTION pg_temp.as_user(p TEXT) RETURNS VOID LANGUAGE plpgsql AS $$
BEGIN
  PERFORM set_config('request.jwt.claims', json_build_object('sub', pg_temp.id(p))::text, true);
  PERFORM set_config('role', 'authenticated', true);
END $$;

CREATE FUNCTION pg_temp.as_admin() RETURNS VOID LANGUAGE plpgsql AS $$
BEGIN
  PERFORM set_config('role', 'postgres', true);
END $$;

CREATE FUNCTION pg_temp.ok(p_label TEXT, p_pass BOOLEAN) RETURNS VOID LANGUAGE plpgsql AS $$
BEGIN
  IF p_pass IS NOT TRUE THEN RAISE EXCEPTION '%', p_label; END IF;
END $$;

-- A row as the server has it, without updated_at
CREATE FUNCTION pg_temp.content(p TEXT) RETURNS JSONB LANGUAGE sql AS $$
  SELECT to_jsonb(r) - 'updated_at' FROM public.rotations r WHERE r.id = pg_temp.id(p)
$$;

CREATE FUNCTION pg_temp.audits(p TEXT) RETURNS INT LANGUAGE sql AS $$
  SELECT count(*)::int FROM public.rotation_audit WHERE rotation_id = pg_temp.id(p)
$$;

-- The crew app's upload: an upsert of whole rows, as the current user
CREATE FUNCTION pg_temp.upload(p_rows JSONB) RETURNS VOID LANGUAGE plpgsql AS $$
BEGIN
  INSERT INTO public.rotations
  SELECT * FROM jsonb_populate_recordset(NULL::public.rotations, p_rows)
  ON CONFLICT (id) DO UPDATE SET
    user_id = EXCLUDED.user_id, start_date = EXCLUDED.start_date, end_date = EXCLUDED.end_date,
    timezone = EXCLUDED.timezone, crew_member = EXCLUDED.crew_member, rotation_type = EXCLUDED.rotation_type,
    notes = EXCLUDED.notes, location = EXCLUDED.location, is_projected = EXCLUDED.is_projected,
    created_at = EXCLUDED.created_at, updated_at = EXCLUDED.updated_at, created_via = EXCLUDED.created_via,
    locked = EXCLUDED.locked, requires_ack = EXCLUDED.requires_ack;
END $$;

-- A row to upload: the server's copy with some fields changed (read as the database owner)
CREATE FUNCTION pg_temp.changed(p TEXT, p_changes JSONB) RETURNS JSONB LANGUAGE sql AS $$
  SELECT to_jsonb(r) || p_changes FROM public.rotations r WHERE r.id = pg_temp.id(p)
$$;

CREATE FUNCTION pg_temp.new_row(p TEXT, p_user TEXT, p_start DATE, p_extra JSONB DEFAULT '{}') RETURNS JSONB
LANGUAGE sql AS $$
  SELECT jsonb_build_object('id', pg_temp.id(p), 'user_id', pg_temp.id(p_user), 'start_date', p_start,
    'end_date', p_start + 2, 'timezone', 'UTC', 'crew_member', 'crew_a', 'rotation_type', 'off',
    'is_projected', false, 'created_at', '2020-01-01', 'updated_at', '2020-01-01',
    'created_via', 'crew', 'locked', false, 'requires_ack', false) || p_extra
$$;

-- The error a statement raises, or 'ok'
CREATE FUNCTION pg_temp.err(p_sql TEXT) RETURNS TEXT LANGUAGE plpgsql AS $$
BEGIN
  EXECUTE p_sql;
  RETURN 'ok';
EXCEPTION WHEN OTHERS THEN
  RETURN SQLSTATE || ' ' || SQLERRM;
END $$;

-- Each case runs on its own and is then undone. A failing case is recorded, not raised, so
-- every case is reported.
CREATE FUNCTION pg_temp.expect(p_label TEXT, p_body TEXT) RETURNS VOID LANGUAGE plpgsql AS $$
BEGIN
  BEGIN
    EXECUTE 'DO $case$ ' || p_body || ' $case$';
    RAISE EXCEPTION 'undo the case' USING ERRCODE = 'X05OK';
  EXCEPTION WHEN OTHERS THEN
    IF SQLSTATE <> 'X05OK' THEN
      INSERT INTO x05_failed (label, detail) VALUES (p_label, SQLSTATE || ' ' || SQLERRM);
    END IF;
  END;
END $$;

INSERT INTO auth.users (id, email, encrypted_password, email_confirmed_at, created_at, updated_at, raw_app_meta_data, raw_user_meta_data, aud, role)
SELECT pg_temp.id(n), 'x05-' || n || '-test@example.com', 'x', now(), now(), now(), '{}', '{}', 'authenticated', 'authenticated'
FROM unnest(ARRAY['m', 'c', 'p', 'e', 'm3', 'q', 'o', 'mgr2']) n;
INSERT INTO organizations (id, name, created_by) VALUES
  (pg_temp.id('org'), 'X05 Org', pg_temp.id('m')),
  (pg_temp.id('org2'), 'X05 Org Two', pg_temp.id('mgr2')),
  (pg_temp.id('org3'), 'X05 Org Three', pg_temp.id('m3'));
INSERT INTO org_memberships (org_id, user_id, role, accepted_at) VALUES
  (pg_temp.id('org'), pg_temp.id('m'), 'manager', now()),
  (pg_temp.id('org'), pg_temp.id('c'), 'crew', now()),
  (pg_temp.id('org'), pg_temp.id('e'), 'crew', now()),
  (pg_temp.id('org'), pg_temp.id('q'), 'crew', NULL),
  (pg_temp.id('org2'), pg_temp.id('mgr2'), 'manager', NULL),
  (pg_temp.id('org2'), pg_temp.id('o'), 'crew', now()),
  (pg_temp.id('org3'), pg_temp.id('m3'), 'manager', now());
INSERT INTO vessels (id, org_id, name) VALUES
  (pg_temp.id('v'), pg_temp.id('org'), 'X05 Vessel'),
  (pg_temp.id('v2'), pg_temp.id('org2'), 'X05 Vessel Two'),
  (pg_temp.id('v3'), pg_temp.id('org3'), 'X05 Vessel Three');
INSERT INTO crew_positions (id, vessel_id, title) VALUES
  (pg_temp.id('pc'), pg_temp.id('v'), 'X05 Deck'), (pg_temp.id('pm'), pg_temp.id('v'), 'X05 Purser'),
  (pg_temp.id('pe'), pg_temp.id('v'), 'X05 Steward'), (pg_temp.id('pq'), pg_temp.id('v'), 'X05 Cook'),
  (pg_temp.id('po'), pg_temp.id('v2'), 'X05 Deck Two');
INSERT INTO crew_assignments (position_id, user_id, start_date) VALUES
  (pg_temp.id('pc'), pg_temp.id('c'), CURRENT_DATE - 10), (pg_temp.id('pm'), pg_temp.id('m'), CURRENT_DATE - 10),
  (pg_temp.id('pe'), pg_temp.id('e'), CURRENT_DATE - 30), (pg_temp.id('pq'), pg_temp.id('q'), CURRENT_DATE - 10),
  (pg_temp.id('po'), pg_temp.id('o'), CURRENT_DATE - 10);
INSERT INTO partnerships (inviter_id, invitee_id, invitee_email, status)
VALUES (pg_temp.id('c'), pg_temp.id('p'), 'x05-p-test@example.com', 'accepted');

-- The schedule, written by the people who'd make it (the audit log needs a signed-in actor):
-- c's own rows (one locked by the manager), manager rows for c (one locked), m's own manager
-- row, and e's rows from before their role ended
SELECT set_config('request.jwt.claims', json_build_object('sub', pg_temp.id('c'))::text, true);
INSERT INTO rotations
SELECT * FROM jsonb_populate_recordset(NULL::rotations, jsonb_build_array(
  pg_temp.new_row('copen', 'c', '2041-01-01', '{"rotation_type":"onboard"}'),
  pg_temp.new_row('clock', 'c', '2041-02-01', '{"locked":true}')));
SELECT set_config('request.jwt.claims', json_build_object('sub', pg_temp.id('m'))::text, true);
INSERT INTO rotations
SELECT * FROM jsonb_populate_recordset(NULL::rotations, jsonb_build_array(
  pg_temp.new_row('mopen', 'c', '2041-03-01', '{"created_via":"manager","requires_ack":true}'),
  pg_temp.new_row('mlock', 'c', '2041-04-01', '{"created_via":"manager","locked":true}'),
  pg_temp.new_row('mown', 'm', '2041-05-01', '{"created_via":"manager"}'),
  pg_temp.new_row('emgr', 'e', '2041-06-01', '{"created_via":"manager"}'),
  pg_temp.new_row('elock', 'e', '2041-07-01', '{"created_via":"manager","locked":true}')));
SELECT set_config('request.jwt.claims', json_build_object('sub', pg_temp.id('e'))::text, true);
INSERT INTO rotations
SELECT * FROM jsonb_populate_recordset(NULL::rotations, jsonb_build_array(
  pg_temp.new_row('ecrew', 'e', '2041-08-01')));
UPDATE crew_assignments SET end_date = CURRENT_DATE - 1 WHERE user_id = pg_temp.id('e');
COMMIT;

-- ── Crew ────────────────────────────────────────────────────────────────────
SELECT pg_temp.expect('crew edits of locked and manager rows keep the server copy, with no error', $b$
DECLARE v_before JSONB := jsonb_build_array(pg_temp.content('mlock'), pg_temp.content('mopen'), pg_temp.content('clock'));
BEGIN
  PERFORM pg_temp.as_user('c');
  UPDATE rotations SET locked = false WHERE id = pg_temp.id('mlock');
  UPDATE rotations SET end_date = '2041-03-20', created_via = 'crew', requires_ack = false WHERE id = pg_temp.id('mopen');
  UPDATE rotations SET end_date = '2041-02-20' WHERE id = pg_temp.id('clock');
  PERFORM pg_temp.as_admin();
  PERFORM pg_temp.ok('a row changed',
    v_before = jsonb_build_array(pg_temp.content('mlock'), pg_temp.content('mopen'), pg_temp.content('clock')));
END $b$);

SELECT pg_temp.expect('crew can''t lock their own row, and get no error', $b$
BEGIN
  PERFORM pg_temp.as_user('c');
  UPDATE rotations SET locked = true, requires_ack = true, created_via = 'manager', end_date = '2041-01-12'
   WHERE id = pg_temp.id('copen');
  PERFORM pg_temp.as_admin();
  PERFORM pg_temp.ok('the row is locked or marked as the manager''s, or the edit was lost',
    (SELECT NOT locked AND NOT requires_ack AND created_via = 'crew' AND end_date = '2041-01-12'
       FROM rotations WHERE id = pg_temp.id('copen')));
END $b$);

SELECT pg_temp.expect('an old app''s mixed upload saves with no error, and keeps locked and manager rows', $b$
DECLARE
  v_before JSONB := jsonb_build_array(pg_temp.content('mlock'), pg_temp.content('clock'));
  v_rows JSONB := jsonb_build_array(
    pg_temp.changed('mlock', '{"end_date":"2041-04-20","locked":false}'),   -- an old Unlock
    pg_temp.changed('clock', '{"end_date":"2041-02-20"}'),
    pg_temp.new_row('upiece', 'c', '2041-03-04', '{"created_via":"manager"}'), -- a split piece
    pg_temp.new_row('ulockin', 'c', '2041-09-01', '{"locked":true}'),          -- an old Lock in
    pg_temp.changed('copen', '{"notes":"edited"}'));
BEGIN
  PERFORM pg_temp.as_user('c');
  PERFORM pg_temp.upload(v_rows);
  PERFORM pg_temp.as_admin();
  PERFORM pg_temp.ok('a locked row changed', v_before = jsonb_build_array(pg_temp.content('mlock'), pg_temp.content('clock')));
  PERFORM pg_temp.ok('the piece marked as the manager''s was saved', pg_temp.content('upiece') IS NULL);
  PERFORM pg_temp.ok('the Lock in row wasn''t saved unlocked',
    (SELECT NOT locked AND created_via = 'crew' FROM rotations WHERE id = pg_temp.id('ulockin')));
  PERFORM pg_temp.ok('the edit of an open crew row was lost',
    (SELECT notes = 'edited' FROM rotations WHERE id = pg_temp.id('copen')));
END $b$);

SELECT pg_temp.expect('an unchanged upload of a locked row writes nothing, whatever updated_at the device has', $b$
DECLARE v_row JSONB := jsonb_build_array(pg_temp.changed('mlock', '{"updated_at":"2001-01-01"}'));
        v_audits INT := pg_temp.audits('mlock');
BEGIN
  PERFORM pg_temp.as_user('c');
  PERFORM pg_temp.upload(v_row);
  PERFORM pg_temp.as_admin();
  PERFORM pg_temp.ok('the row was written',
    (SELECT updated_at = '2020-01-01' FROM rotations WHERE id = pg_temp.id('mlock')) AND pg_temp.audits('mlock') = v_audits);
END $b$);

SELECT pg_temp.expect('a changed upload of a manager row keeps the server copy and makes the device fetch it again', $b$
DECLARE v_before JSONB := pg_temp.content('mopen');
        v_row JSONB := jsonb_build_array(pg_temp.changed('mopen', '{"end_date":"2041-03-20","notes":"mine"}'));
        v_audits INT := pg_temp.audits('mopen');
BEGIN
  PERFORM pg_temp.as_user('c');
  PERFORM pg_temp.upload(v_row);
  PERFORM pg_temp.as_admin();
  PERFORM pg_temp.ok('the row changed', pg_temp.content('mopen') = v_before);
  PERFORM pg_temp.ok('updated_at didn''t move', (SELECT updated_at > '2020-01-01' FROM rotations WHERE id = pg_temp.id('mopen')));
  PERFORM pg_temp.ok('the audit log has a row for a write that changed nothing', pg_temp.audits('mopen') = v_audits);
END $b$);

SELECT pg_temp.expect('crew can''t create rows marked as the manager''s, locked, or waiting for an acknowledgement', $b$
BEGIN
  PERFORM pg_temp.as_user('c');
  INSERT INTO rotations (id, user_id, start_date, end_date, rotation_type, crew_member, created_via)
  VALUES (pg_temp.id('new1'), pg_temp.id('c'), '2041-11-01', '2041-11-02', 'off', 'crew_a', 'manager');
  INSERT INTO rotations (id, user_id, start_date, end_date, rotation_type, crew_member, locked, requires_ack)
  VALUES (pg_temp.id('new2'), pg_temp.id('c'), '2041-11-03', '2041-11-04', 'off', 'crew_a', true, true);
  PERFORM pg_temp.as_admin();
  PERFORM pg_temp.ok('a manager-marked row was saved', pg_temp.content('new1') IS NULL);
  PERFORM pg_temp.ok('a locked row was saved locked',
    (SELECT NOT locked AND NOT requires_ack AND created_via = 'crew' FROM rotations WHERE id = pg_temp.id('new2')));
END $b$);

SELECT pg_temp.expect('crew edits keep who a row belongs to and its id', $b$
BEGIN
  PERFORM pg_temp.as_user('c');
  UPDATE rotations SET user_id = pg_temp.id('p'), notes = 'moved' WHERE id = pg_temp.id('copen');
  UPDATE rotations SET id = pg_temp.id('cmoved') WHERE id = pg_temp.id('copen');
  PERFORM pg_temp.as_admin();
  PERFORM pg_temp.ok('the row moved to the partner, or its edit was lost',
    (SELECT user_id = pg_temp.id('c') AND notes = 'moved' FROM rotations WHERE id = pg_temp.id('copen')));
  PERFORM pg_temp.ok('the row''s id changed', pg_temp.content('cmoved') IS NULL);
END $b$);

-- An upload of a row that's already here goes on to the update rules, so it must hold the
-- row until it's saved: otherwise a delete of that row at the same moment would let the
-- upload through as a new row, as sent. One session can't race, so this checks that the
-- row is held (its xmax) once the upload is past the guard.
SELECT pg_temp.expect('an upload of a row that''s here holds the row, so a delete at the same moment can''t make it a new locked row', $b$
DECLARE v_before TEXT := (SELECT xmax::text FROM rotations WHERE id = pg_temp.id('copen'));
        v_row JSONB := jsonb_build_array(
          pg_temp.changed('copen', '{"locked":true,"created_via":"manager","requires_ack":true}'));
        v_got TEXT;
BEGIN
  CREATE FUNCTION public.x05_probe() RETURNS trigger LANGUAGE plpgsql AS $p$
  BEGIN
    RAISE EXCEPTION '%', (SELECT xmax FROM public.rotations WHERE id = NEW.id) USING ERRCODE = 'X05PR';
  END $p$;
  CREATE TRIGGER rotations_guard_zz_probe BEFORE INSERT ON public.rotations
    FOR EACH ROW EXECUTE FUNCTION public.x05_probe();
  PERFORM pg_temp.as_user('c');
  v_got := pg_temp.err(format('SELECT pg_temp.upload(%L)', v_row));
  PERFORM pg_temp.as_admin();
  PERFORM pg_temp.ok('the upload didn''t reach the probe: ' || v_got, v_got LIKE 'X05PR %');
  PERFORM pg_temp.ok('nobody held the row while the upload decided (xmax ' || v_got || ', before ' || v_before || ')',
    v_got NOT IN ('X05PR ' || v_before, 'X05PR 0'));
END $b$);

SELECT pg_temp.expect('crew deletes and Reset All keep locked and manager rows', $b$
DECLARE v_n INT;
BEGIN
  PERFORM pg_temp.as_user('c');
  DELETE FROM rotations WHERE id IN (pg_temp.id('mlock'), pg_temp.id('mopen'), pg_temp.id('clock'));
  GET DIAGNOSTICS v_n = ROW_COUNT;
  PERFORM pg_temp.ok('deleting by id removed ' || v_n || ' rows', v_n = 0);
  DELETE FROM rotations WHERE user_id = pg_temp.id('c') AND is_projected = false;   -- Reset All
  PERFORM pg_temp.as_admin();
  PERFORM pg_temp.ok('Reset All removed the wrong rows',
    (SELECT array_agg(id ORDER BY start_date) FROM rotations WHERE user_id = pg_temp.id('c'))
    = ARRAY[pg_temp.id('clock'), pg_temp.id('mopen'), pg_temp.id('mlock')]);
END $b$);

-- ── Partners ────────────────────────────────────────────────────────────────
SELECT pg_temp.expect('a partner can''t change, create or delete locked or manager rows', $b$
DECLARE v_before JSONB := jsonb_build_array(pg_temp.content('mlock'), pg_temp.content('mopen'));
BEGIN
  PERFORM pg_temp.as_user('p');
  UPDATE rotations SET end_date = '2041-03-25' WHERE id = pg_temp.id('mopen');
  UPDATE rotations SET locked = false, end_date = '2041-04-25' WHERE id = pg_temp.id('mlock');
  UPDATE rotations SET locked = true WHERE id = pg_temp.id('copen');
  PERFORM pg_temp.upload(jsonb_build_array(
    pg_temp.new_row('pnew1', 'c', '2041-11-01', '{"created_via":"manager"}'),
    pg_temp.new_row('pnew2', 'c', '2041-11-05', '{"locked":true}')));
  DELETE FROM rotations WHERE id IN (pg_temp.id('mopen'), pg_temp.id('mlock'));
  PERFORM pg_temp.as_admin();
  PERFORM pg_temp.ok('a locked or manager row changed',
    v_before = jsonb_build_array(pg_temp.content('mlock'), pg_temp.content('mopen')));
  PERFORM pg_temp.ok('the partner locked a row', (SELECT NOT locked FROM rotations WHERE id = pg_temp.id('copen')));
  PERFORM pg_temp.ok('the partner made a manager-marked row', pg_temp.content('pnew1') IS NULL);
  PERFORM pg_temp.ok('the partner made a locked row',
    (SELECT NOT locked AND created_via = 'crew' FROM rotations WHERE id = pg_temp.id('pnew2')));
END $b$);

SELECT pg_temp.expect('only the owner deletes their rows, even rows they can edit', $b$
DECLARE v_n INT;
BEGIN
  PERFORM pg_temp.as_user('p');
  DELETE FROM rotations WHERE id = pg_temp.id('copen');
  GET DIAGNOSTICS v_n = ROW_COUNT;
  PERFORM pg_temp.ok('the partner deleted ' || v_n || ' rows', v_n = 0);
  PERFORM pg_temp.as_admin();
  PERFORM pg_temp.ok('the open crew row is gone', pg_temp.content('copen') IS NOT NULL);
END $b$);

-- ── Managers ────────────────────────────────────────────────────────────────
SELECT pg_temp.expect('managers must unlock before editing or deleting (RT423), checked after access', $b$
DECLARE v_before JSONB := pg_temp.content('mlock');
        v_err TEXT;
        v_audits INT;
BEGIN
  PERFORM pg_temp.as_user('m3');
  v_err := pg_temp.err(format('SELECT manager_delete_rotation(%L)', pg_temp.id('mlock')));
  PERFORM pg_temp.ok('another org''s manager got ' || v_err, v_err LIKE 'P0001 Not authorized%');
  v_err := pg_temp.err(format($q$SELECT manager_upsert_rotation(%L, '2041-04-01', '2041-04-12', 'off', 'crew_a', %L)$q$,
                              pg_temp.id('c'), pg_temp.id('mlock')));
  PERFORM pg_temp.ok('another org''s manager editing got ' || v_err, v_err LIKE 'P0001 Not authorized%');
  PERFORM pg_temp.as_user('m');
  v_err := pg_temp.err(format($q$SELECT manager_upsert_rotation(%L, '2041-04-01', '2041-04-12', 'off', 'crew_a', %L)$q$,
                              pg_temp.id('m'), pg_temp.id('mlock')));
  PERFORM pg_temp.ok('editing a locked row as someone else''s gave ' || v_err, v_err LIKE 'RT409 %');
  v_err := pg_temp.err(format('SELECT manager_delete_rotation(%L)', pg_temp.id('mlock')));
  PERFORM pg_temp.ok('deleting a locked row gave ' || v_err, v_err = 'RT423 Rotation is locked: unlock it first');
  v_err := pg_temp.err(format($q$SELECT manager_upsert_rotation(%L, '2041-04-01', '2041-04-12', 'off', 'crew_a', %L)$q$,
                              pg_temp.id('c'), pg_temp.id('mlock')));
  PERFORM pg_temp.ok('editing a locked row gave ' || v_err, v_err = 'RT423 Rotation is locked: unlock it first');
  PERFORM pg_temp.as_admin();
  PERFORM pg_temp.ok('the locked row changed', pg_temp.content('mlock') = v_before);
  v_audits := pg_temp.audits('mlock');
  PERFORM pg_temp.as_user('m');
  PERFORM manager_set_rotation_lock(pg_temp.id('mlock'), false);
  PERFORM manager_upsert_rotation(pg_temp.id('c'), '2041-04-01', '2041-04-12', 'off', 'crew_a', pg_temp.id('mlock'));
  PERFORM pg_temp.as_admin();
  PERFORM pg_temp.ok('the unlock and edit weren''t both audited', pg_temp.audits('mlock') = v_audits + 2);
  PERFORM pg_temp.as_user('m');
  PERFORM manager_delete_rotation(pg_temp.id('mlock'));
  PERFORM manager_upsert_rotation(pg_temp.id('c'), '2041-03-01', '2041-03-15', 'onboard', 'crew_a', pg_temp.id('mopen'));
  PERFORM pg_temp.as_admin();
  PERFORM pg_temp.ok('the unlocked row wasn''t deleted', pg_temp.content('mlock') IS NULL);
  PERFORM pg_temp.ok('the open manager row wasn''t edited',
    (SELECT end_date = '2041-03-15' FROM rotations WHERE id = pg_temp.id('mopen')));
END $b$);

SELECT pg_temp.expect('managers write crew rows only through the manager functions', $b$
DECLARE v_before JSONB := jsonb_build_array(pg_temp.content('mlock'), pg_temp.content('mopen'), pg_temp.content('copen'));
        v_row JSONB := jsonb_build_array(pg_temp.changed('copen', '{"end_date":"2041-01-20"}'));
        v_err TEXT;
        v_n INT;
        v_total INT := 0;
BEGIN
  PERFORM pg_temp.as_user('m');
  v_err := pg_temp.err(format($q$INSERT INTO rotations (id, user_id, start_date, end_date, rotation_type, crew_member)
                                 VALUES (%L, %L, '2041-11-10', '2041-11-12', 'off', 'crew_a')$q$,
                              pg_temp.id('mdirect'), pg_temp.id('c')));
  PERFORM pg_temp.ok('a direct insert for crew gave ' || v_err, v_err LIKE '42501 %');
  v_err := pg_temp.err(format('SELECT pg_temp.upload(%L)', v_row));
  PERFORM pg_temp.ok('an upload of a crew row gave ' || v_err, v_err LIKE '42501 %');
  UPDATE rotations SET locked = false WHERE id = pg_temp.id('mlock');
  GET DIAGNOSTICS v_n = ROW_COUNT; v_total := v_total + v_n;
  UPDATE rotations SET end_date = end_date + 5 WHERE id IN (pg_temp.id('mopen'), pg_temp.id('copen'));
  GET DIAGNOSTICS v_n = ROW_COUNT; v_total := v_total + v_n;
  DELETE FROM rotations WHERE id IN (pg_temp.id('mlock'), pg_temp.id('mopen'), pg_temp.id('copen'));
  GET DIAGNOSTICS v_n = ROW_COUNT; v_total := v_total + v_n;
  PERFORM pg_temp.ok('direct updates and deletes touched ' || v_total || ' crew rows', v_total = 0);
  PERFORM pg_temp.as_admin();
  PERFORM pg_temp.ok('a crew row changed',
    v_before = jsonb_build_array(pg_temp.content('mlock'), pg_temp.content('mopen'), pg_temp.content('copen')));
  PERFORM pg_temp.ok('the direct insert was saved', pg_temp.content('mdirect') IS NULL);
END $b$);

SELECT pg_temp.expect('a manager schedules, edits and locks their own days in management, but not from the crew app', $b$
DECLARE v_id UUID; v_before JSONB := pg_temp.content('mown');
BEGIN
  PERFORM pg_temp.as_user('m');
  v_id := manager_upsert_rotation(pg_temp.id('m'), '2041-12-01', '2041-12-05', 'onboard', 'crew_a');
  PERFORM manager_upsert_rotation(pg_temp.id('m'), '2041-12-01', '2041-12-06', 'onboard', 'crew_a', v_id);
  PERFORM manager_set_rotation_lock(v_id, true);
  PERFORM manager_set_rotation_lock(v_id, false);
  PERFORM manager_delete_rotation(v_id);
  UPDATE rotations SET end_date = '2041-05-20' WHERE id = pg_temp.id('mown');
  DELETE FROM rotations WHERE id = pg_temp.id('mown');
  PERFORM pg_temp.as_admin();
  PERFORM pg_temp.ok('the crew app changed a manager row', pg_temp.content('mown') = v_before);
END $b$);

SELECT pg_temp.expect('an old app''s lock-all on a manager row from a save doesn''t stop Undo', $b$
DECLARE v_save JSONB; v_id UUID;
BEGIN
  PERFORM pg_temp.as_user('m');
  v_save := manager_apply_rotation_batch(jsonb_build_array(jsonb_build_object('user_id', pg_temp.id('c'),
    'start_date', '2041-10-01', 'end_date', '2041-10-05', 'rotation_type', 'off', 'crew_member', 'crew_a')));
  PERFORM pg_temp.as_admin();
  SELECT id INTO v_id FROM rotations WHERE user_id = pg_temp.id('c') AND start_date = '2041-10-01';
  PERFORM pg_temp.as_user('c');
  PERFORM pg_temp.upload((SELECT jsonb_agg(to_jsonb(r) || '{"locked":true}') FROM rotations r WHERE r.id = v_id));
  PERFORM pg_temp.as_user('m');
  PERFORM manager_undo_rotation_batch((v_save->>'batch_id')::uuid);
  PERFORM pg_temp.as_admin();
  PERFORM pg_temp.ok('Undo left the row', NOT EXISTS (SELECT 1 FROM rotations WHERE id = v_id));
END $b$);

-- ── Nobody manages them any more ────────────────────────────────────────────
SELECT pg_temp.expect('someone with no current managed role can edit and delete their manager and locked rows', $b$
DECLARE v_n INT;
BEGIN
  PERFORM pg_temp.as_user('e');
  UPDATE rotations SET end_date = '2041-06-20' WHERE id = pg_temp.id('emgr');
  UPDATE rotations SET end_date = '2041-07-20' WHERE id = pg_temp.id('elock');
  PERFORM pg_temp.as_admin();
  PERFORM pg_temp.ok('their edits were lost',
    (SELECT array_agg(end_date ORDER BY start_date) FROM rotations WHERE id IN (pg_temp.id('emgr'), pg_temp.id('elock')))
    = ARRAY['2041-06-20'::date, '2041-07-20'::date]);
  PERFORM pg_temp.ok('an edit changed who made the row or its lock',
    (SELECT bool_and(created_via = 'manager') AND bool_or(locked) FROM rotations
      WHERE id IN (pg_temp.id('emgr'), pg_temp.id('elock'))));
  PERFORM pg_temp.as_user('e');
  DELETE FROM rotations WHERE id IN (pg_temp.id('emgr'), pg_temp.id('elock'));
  GET DIAGNOSTICS v_n = ROW_COUNT;
  PERFORM pg_temp.ok('deleted ' || v_n || ' of 2 rows', v_n = 2);
END $b$);

SELECT pg_temp.expect('someone with no current managed role still can''t lock rows or mark them as the manager''s', $b$
BEGIN
  PERFORM pg_temp.as_user('e');
  INSERT INTO rotations (id, user_id, start_date, end_date, rotation_type, crew_member, created_via, locked)
  VALUES (pg_temp.id('enew'), pg_temp.id('e'), '2041-11-01', '2041-11-02', 'off', 'crew_a', 'manager', true);
  UPDATE rotations SET locked = true, created_via = 'manager', requires_ack = true WHERE id = pg_temp.id('ecrew');
  PERFORM pg_temp.as_admin();
  PERFORM pg_temp.ok('the new row wasn''t saved as theirs and unlocked',
    (SELECT created_via = 'crew' AND NOT locked FROM rotations WHERE id = pg_temp.id('enew')));
  PERFORM pg_temp.ok('their own row became locked or the manager''s',
    (SELECT created_via = 'crew' AND NOT locked AND NOT requires_ack FROM rotations WHERE id = pg_temp.id('ecrew')));
END $b$);

-- ── Who counts as managed ───────────────────────────────────────────────────
SELECT pg_temp.expect('is_managed_crew answers only for the caller and their partner', $b$
DECLARE v_got TEXT := '';
        v_case RECORD;
BEGIN
  FOR v_case IN SELECT * FROM (VALUES
      ('c', 'c', true), ('p', 'c', true), ('m', 'm', true),    -- self, partner, a manager aboard
      ('c', 'm', false), ('m3', 'c', false), ('m3', 'm3', false), -- someone else, a stranger, no role
      ('p', 'p', false), ('e', 'e', false), ('q', 'q', false),   -- no role, ended role, not accepted
      ('o', 'o', false), ('c', 'e', false)) t(caller, target, expected)
  LOOP
    PERFORM pg_temp.as_user(v_case.caller);
    IF public.is_managed_crew(pg_temp.id(v_case.target)) IS DISTINCT FROM v_case.expected THEN
      v_got := v_got || format(' %s asking about %s', v_case.caller, v_case.target);
    END IF;
  END LOOP;
  PERFORM set_config('request.jwt.claims', '', true);
  IF public.is_managed_crew(pg_temp.id('c')) IS DISTINCT FROM false THEN v_got := v_got || ' nobody signed in'; END IF;
  PERFORM pg_temp.as_admin();
  PERFORM pg_temp.ok('wrong answer for' || v_got, v_got = '');
  PERFORM pg_temp.ok('grants: signed-in users only',
    has_function_privilege('authenticated', 'public.is_managed_crew(uuid)', 'EXECUTE')
    AND NOT has_function_privilege('anon', 'public.is_managed_crew(uuid)', 'EXECUTE')
    AND NOT has_function_privilege('authenticated', 'public.guard_direct_rotation_write()', 'EXECUTE'));
END $b$);

SELECT pg_temp.expect('a role ending today still has a manager', $b$
BEGIN
  UPDATE crew_assignments SET end_date = CURRENT_DATE WHERE user_id = pg_temp.id('c');
  PERFORM pg_temp.as_user('c');
  PERFORM pg_temp.ok('a role ending today doesn''t count', public.is_managed_crew(pg_temp.id('c')));
  PERFORM pg_temp.as_admin();
END $b$);

-- ── 031's one-off clean-ups, on the rows added before it ────────────────────
SELECT pg_temp.expect('031 unlocked rows crew locked, all dates, and kept managers'' locks', $b$
BEGIN
  PERFORM pg_temp.ok('a row crew or a partner locked is still locked: ' || (
      SELECT string_agg(n, ', ') FROM unnest(ARRAY['lockin', 'past', 'partner', 'xorg', 'selflock', 'noaudit', 'rpast', 'hlock']) n
       WHERE (SELECT locked FROM rotations WHERE id = pg_temp.id(n)) IS NOT FALSE),
    NOT EXISTS (SELECT 1 FROM rotations WHERE locked AND id IN (SELECT pg_temp.id(n)
      FROM unnest(ARRAY['lockin', 'past', 'partner', 'xorg', 'selflock', 'noaudit', 'rpast', 'hlock']) n)));
  PERFORM pg_temp.ok('a manager''s lock was removed',
    (SELECT count(*) = 4 AND bool_and(locked) FROM rotations
      WHERE id IN (pg_temp.id('slock'), pg_temp.id('minsert'), pg_temp.id('m1lock'))
         OR (user_id = pg_temp.id('m0') AND start_date = '2040-08-01')));
  PERFORM pg_temp.ok('the clean-up isn''t recorded as the made-up user in its own batch',
    EXISTS (SELECT 1 FROM rotation_audit WHERE rotation_id = pg_temp.id('lockin') AND action = 'UPDATE'
             AND actor_id = '00000000-0000-0000-0000-000000000031'
             AND batch_id = '00000000-0000-0000-0000-000000000031'
             AND (after_data->>'locked') = 'false'));
END $b$);

SELECT pg_temp.expect('031 made crew-made pieces marked as the manager''s crew rows again', $b$
BEGIN
  PERFORM pg_temp.ok('the piece is still the manager''s',
    (SELECT created_via = 'crew' AND NOT requires_ack FROM rotations WHERE id = pg_temp.id('piece')));
  PERFORM pg_temp.ok('a manager''s row stopped being the manager''s',
    (SELECT count(*) = 7 AND bool_and(created_via = 'manager') FROM rotations
      WHERE id IN (pg_temp.id('minsert'), pg_temp.id('x2own'))
         OR (user_id = pg_temp.id('m0') AND start_date = '2040-07-01')
         OR (user_id = pg_temp.id('c0') AND start_date IN ('2040-09-01', '2040-12-10'))
         OR (user_id = pg_temp.id('m1') AND start_date = '2040-11-01')
         OR (user_id = pg_temp.id('x1') AND start_date = '2040-12-01')));
END $b$);

SELECT pg_temp.expect('the schedule still shows a past row 031 unlocked for someone whose role ended', $b$
BEGIN
  PERFORM pg_temp.as_user('m0');
  PERFORM pg_temp.ok('the past row of someone whose role ended isn''t shown',
    EXISTS (SELECT 1 FROM get_vessel_rotations(pg_temp.id('sv'), CURRENT_DATE - 90, CURRENT_DATE + 30)
             WHERE rotation_id = pg_temp.id('hlock')));
  PERFORM pg_temp.as_admin();
  PERFORM pg_temp.ok('their past row is still locked', (SELECT NOT locked FROM rotations WHERE id = pg_temp.id('hlock')));
END $b$);

SELECT pg_temp.expect('the kept-history view still shows a past row 031 unlocked for a removed person', $b$
DECLARE v_shown UUID[];
BEGIN
  PERFORM pg_temp.as_user('m0');
  SELECT array_agg(rotation_id) INTO v_shown
    FROM get_vessel_rotations(pg_temp.id('sv'), CURRENT_DATE - 90, CURRENT_DATE + 30) WHERE user_id = pg_temp.id('r0');
  PERFORM pg_temp.ok('the removed person''s past rows aren''t both shown',
    v_shown @> ARRAY[pg_temp.id('rpast'), pg_temp.id('rpast2')]);
  PERFORM pg_temp.as_admin();
  PERFORM pg_temp.ok('the removed person''s past row is still locked',
    (SELECT NOT locked FROM rotations WHERE id = pg_temp.id('rpast')));
  -- Anything they change themselves after removal still drops out, as before
  PERFORM pg_temp.as_user('r0');
  UPDATE rotations SET notes = 'later' WHERE id = pg_temp.id('rpast2');
  PERFORM pg_temp.as_user('m0');
  PERFORM pg_temp.ok('a row changed after removal is shown',
    NOT EXISTS (SELECT 1 FROM get_vessel_rotations(pg_temp.id('sv'), CURRENT_DATE - 90, CURRENT_DATE + 30)
                 WHERE rotation_id = pg_temp.id('rpast2')));
END $b$);

-- ── Cleanup, then the result ────────────────────────────────────────────────
BEGIN;
SELECT set_config('request.jwt.claims', json_build_object('sub', pg_temp.id('m'))::text, true);
DELETE FROM rotations WHERE user_id IN (SELECT pg_temp.id(n) FROM unnest(ARRAY['m', 'c', 'p', 'e', 'm3', 'q', 'o', 'mgr2', 'm0', 'c0', 'p0', 'r0', 'm1', 'x1', 'x2', 'h0', 'c2', 'p2']) n);
DELETE FROM rotation_audit WHERE user_id IN (SELECT pg_temp.id(n) FROM unnest(ARRAY['m', 'c', 'p', 'e', 'm3', 'q', 'o', 'mgr2', 'm0', 'c0', 'p0', 'r0', 'm1', 'x1', 'x2', 'h0', 'c2', 'p2']) n);
DELETE FROM partnerships WHERE inviter_id IN (pg_temp.id('c'), pg_temp.id('c0'), pg_temp.id('c2'));
DELETE FROM crew_assignments WHERE user_id IN (SELECT pg_temp.id(n) FROM unnest(ARRAY['m', 'c', 'e', 'q', 'o', 'm0', 'c0', 'r0', 'm1', 'x1', 'h0']) n);
DELETE FROM crew_positions WHERE vessel_id IN (pg_temp.id('v'), pg_temp.id('v2'), pg_temp.id('v3'), pg_temp.id('sv'));
DELETE FROM vessels WHERE id IN (pg_temp.id('v'), pg_temp.id('v2'), pg_temp.id('v3'), pg_temp.id('sv'));
DELETE FROM org_memberships WHERE org_id IN (pg_temp.id('org'), pg_temp.id('org2'), pg_temp.id('org3'), pg_temp.id('so'), pg_temp.id('so2'));
DELETE FROM organizations WHERE id IN (pg_temp.id('org'), pg_temp.id('org2'), pg_temp.id('org3'), pg_temp.id('so'), pg_temp.id('so2'));
DELETE FROM auth.users WHERE id IN (SELECT pg_temp.id(n) FROM unnest(ARRAY['m', 'c', 'p', 'e', 'm3', 'q', 'o', 'mgr2', 'm0', 'c0', 'p0', 'r0', 'm1', 'x1', 'x2', 'h0', 'c2', 'p2']) n);
COMMIT;

DO $$
BEGIN
  IF EXISTS (SELECT 1 FROM x05_failed) THEN
    RAISE EXCEPTION 'X-05 FIXTURE FAILED:%', (SELECT string_agg(E'\n  - ' || label || ': ' || detail, '' ORDER BY ord) FROM x05_failed);
  END IF;
END $$;
SELECT 'X05_OK';
SQL

# ---------------------------------------------------------------------------
# R9-6 Fixture: rows cleared by Reset All stay cleared (032)
#
# Reset All (clear_my_rotations) deletes the person's rows of one type and saves the
# server's time on their profile. A direct write that adds a row of theirs which isn't on
# the server, made and last changed before that time, is skipped without an error: a row
# waiting on one of their devices, an older app version, or their partner's. Rows on the
# server, newer rows, other people's rows, the other type, the service role and the
# manager functions are unaffected. Before 032 there's no server time, so the fixture
# clears the way the app did and those rows come back.
# ---------------------------------------------------------------------------
echo "==> Running R9-6 fixture (Reset All keeps cleared rows cleared)..."

run_fixture "R9-6" R96_OK "rows cleared by Reset All stay cleared" <<'SQL'
CREATE FUNCTION pg_temp.id(p TEXT) RETURNS UUID LANGUAGE sql IMMUTABLE AS
$$ SELECT md5('r96-' || p)::uuid $$;

CREATE FUNCTION pg_temp.act(p TEXT, p_role TEXT DEFAULT 'authenticated') RETURNS VOID LANGUAGE plpgsql AS $$
BEGIN
  PERFORM set_config('role', 'postgres', true);
  PERFORM set_config('request.jwt.claims', json_build_object('sub', pg_temp.id(p))::text, true);
  IF p <> 'postgres' THEN PERFORM set_config('role', p_role, true); END IF;
END $$;

-- A row as the crew app uploads it
CREATE FUNCTION pg_temp.row(p_id TEXT, p_owner TEXT, p_projected BOOLEAN, p_created TIMESTAMPTZ,
                            p_updated TIMESTAMPTZ, p_end INT DEFAULT 44) RETURNS JSONB LANGUAGE sql AS $$
  SELECT jsonb_build_object('id', pg_temp.id(p_id), 'user_id', pg_temp.id(p_owner),
    'start_date', CURRENT_DATE + 40, 'end_date', CURRENT_DATE + p_end, 'rotation_type', 'off',
    'crew_member', 'crew_a', 'is_projected', p_projected, 'created_at', p_created, 'updated_at', p_updated)
$$;

-- An upload, shaped as PostgREST sends it: one statement for the batch, every sent column
-- set on conflict (id and the device's times included)
CREATE FUNCTION pg_temp.upload(p_rows JSONB) RETURNS VOID LANGUAGE plpgsql AS $$
BEGIN
  INSERT INTO public.rotations (id, user_id, start_date, end_date, rotation_type, crew_member, is_projected, created_at, updated_at)
  SELECT id, user_id, start_date, end_date, rotation_type, crew_member, is_projected, created_at, updated_at
    FROM jsonb_populate_recordset(NULL::public.rotations, p_rows)
  ON CONFLICT (id) DO UPDATE SET
    id = EXCLUDED.id, user_id = EXCLUDED.user_id, start_date = EXCLUDED.start_date, end_date = EXCLUDED.end_date,
    rotation_type = EXCLUDED.rotation_type, crew_member = EXCLUDED.crew_member, is_projected = EXCLUDED.is_projected,
    created_at = EXCLUDED.created_at, updated_at = EXCLUDED.updated_at;
END $$;

CREATE FUNCTION pg_temp.up(p_id TEXT, p_owner TEXT, p_projected BOOLEAN, p_created TIMESTAMPTZ,
                           p_updated TIMESTAMPTZ, p_end INT DEFAULT 44) RETURNS VOID LANGUAGE sql AS $$
  SELECT pg_temp.upload(jsonb_build_array(pg_temp.row(p_id, p_owner, p_projected, p_created, p_updated, p_end)))
$$;

CREATE FUNCTION pg_temp.has(p_id TEXT) RETURNS BOOLEAN LANGUAGE sql AS
$$ SELECT EXISTS (SELECT 1 FROM public.rotations WHERE id = pg_temp.id(p_id)) $$;

-- A profile's clear time, read so this compiles before 032 too
CREATE FUNCTION pg_temp.cleared(p TEXT, p_col TEXT) RETURNS TIMESTAMPTZ LANGUAGE sql AS
$$ SELECT (to_jsonb(pr) ->> p_col)::timestamptz FROM public.profiles pr WHERE pr.id = pg_temp.id(p) $$;

CREATE FUNCTION pg_temp.has_032() RETURNS BOOLEAN LANGUAGE sql AS
$$ SELECT to_regprocedure('public.clear_my_rotations(boolean)') IS NOT NULL $$;

-- Reset All of one type, as the current user: 032's function, or before it, as the app did
CREATE FUNCTION pg_temp.clear(p_projected BOOLEAN) RETURNS TIMESTAMPTZ LANGUAGE plpgsql AS $$
DECLARE v_at TIMESTAMPTZ;
BEGIN
  IF pg_temp.has_032() THEN
    EXECUTE 'SELECT public.clear_my_rotations($1)' INTO v_at USING p_projected;
    RETURN v_at;
  END IF;
  DELETE FROM public.rotations WHERE user_id = (SELECT auth.uid()) AND is_projected = p_projected;
  RETURN now();
END $$;

CREATE FUNCTION pg_temp.clear_time(p_owner TEXT, p_projected BOOLEAN) RETURNS TIMESTAMPTZ LANGUAGE plpgsql AS $$
DECLARE v_at TIMESTAMPTZ;
BEGIN
  EXECUTE 'SELECT public.rotation_clear_time($1, $2)' INTO v_at USING pg_temp.id(p_owner), p_projected;
  RETURN v_at;
END $$;

-- m manages c, p is c's partner, o hasn't cleared, u has no manager now but has rows a
-- manager once marked
DO $$
DECLARE
  v_org     UUID;
  v_vessel  UUID;
  v_pos     UUID;
  v_old     TIMESTAMPTZ := now() - interval '2 days';
  v_new     TIMESTAMPTZ := now() + interval '1 second';
  v_at      TIMESTAMPTZ;
  v_again   TIMESTAMPTZ;
  v_far     TIMESTAMPTZ := date_trunc('milliseconds', now() + interval '1 day');
  v_mgr_row UUID;
  v_users   UUID[] := ARRAY(SELECT pg_temp.id(n) FROM unnest(ARRAY['m', 'c', 'p', 'o', 'u']) n);
  v_fail    TEXT[] := '{}';
BEGIN
  PERFORM pg_temp.act('postgres');
  INSERT INTO auth.users (id, email, encrypted_password, email_confirmed_at, created_at, updated_at, raw_app_meta_data, raw_user_meta_data, aud, role)
  SELECT pg_temp.id(n), 'r96-' || n || '-test@example.com', 'x', now(), now(), now(), '{}', '{}', 'authenticated', 'authenticated'
  FROM unnest(ARRAY['m', 'c', 'p', 'o', 'u']) n;
  INSERT INTO profiles (id) SELECT unnest(v_users) ON CONFLICT (id) DO NOTHING;

  INSERT INTO organizations (name, created_by) VALUES ('R96 Org', pg_temp.id('m')) RETURNING id INTO v_org;
  INSERT INTO org_memberships (org_id, user_id, role, accepted_at)
  VALUES (v_org, pg_temp.id('m'), 'manager', now()), (v_org, pg_temp.id('c'), 'crew', now());
  INSERT INTO vessels (org_id, name) VALUES (v_org, 'R96 Vessel') RETURNING id INTO v_vessel;
  INSERT INTO crew_positions (vessel_id, title) VALUES (v_vessel, 'R96 Officer') RETURNING id INTO v_pos;
  INSERT INTO crew_assignments (position_id, user_id, start_date) VALUES (v_pos, pg_temp.id('c'), CURRENT_DATE - 10);
  INSERT INTO partnerships (inviter_id, invitee_id, invitee_email, status)
  VALUES (pg_temp.id('c'), pg_temp.id('p'), 'r96-p-test@example.com', 'accepted');
  -- u's rows from when a manager had them
  INSERT INTO rotations (id, user_id, start_date, end_date, rotation_type, crew_member, created_via, locked, created_at, updated_at)
  VALUES (pg_temp.id('u_mgr'), pg_temp.id('u'), CURRENT_DATE + 40, CURRENT_DATE + 44, 'onboard', 'crew_a', 'manager', false, v_old, v_old),
         (pg_temp.id('u_lock'), pg_temp.id('u'), CURRENT_DATE + 50, CURRENT_DATE + 54, 'onboard', 'crew_a', 'crew', true, v_old, v_old);

  -- ── Before the clear ──────────────────────────────────────────────────────
  PERFORM pg_temp.act('c');
  PERFORM pg_temp.up('mine', 'c', false, v_old, v_old);
  PERFORM pg_temp.up('held', 'c', false, v_old, v_old, 45);
  PERFORM pg_temp.up('nullproj', 'c', NULL, v_old, v_old);
  PERFORM pg_temp.up('guess', 'c', true, v_old, v_old);
  PERFORM pg_temp.act('p');
  PERFORM pg_temp.up('p_own', 'p', false, v_old, v_old);
  PERFORM pg_temp.act('m');
  v_mgr_row := manager_upsert_rotation(pg_temp.id('c'), CURRENT_DATE + 60, CURRENT_DATE + 70, 'onboard', 'crew_a');
  PERFORM manager_set_rotation_lock(pg_temp.id('held'), true);

  -- ── Reset All of confirmed rows, by c (managed) and u (not managed) ───────
  PERFORM pg_temp.act('c');
  v_at := pg_temp.clear(false);
  PERFORM pg_temp.act('u');
  PERFORM pg_temp.clear(false);

  PERFORM pg_temp.act('postgres');
  IF pg_temp.has('mine') THEN v_fail := v_fail || 'the clear left a crew row'::text; END IF;
  IF pg_temp.has('nullproj') THEN v_fail := v_fail || 'the clear left a row with no is_projected value'::text; END IF;
  IF NOT pg_temp.has('guess') THEN v_fail := v_fail || 'the clear removed the other type'::text; END IF;
  IF NOT EXISTS (SELECT 1 FROM rotations WHERE id = v_mgr_row) THEN
    v_fail := v_fail || 'the clear removed the manager''s row'::text;
  END IF;
  IF NOT pg_temp.has('held') THEN v_fail := v_fail || 'the clear removed a locked row'::text; END IF;
  IF NOT pg_temp.has('p_own') THEN v_fail := v_fail || 'the clear removed the partner''s own row'::text; END IF;
  IF pg_temp.has('u_mgr') OR pg_temp.has('u_lock') THEN
    v_fail := v_fail || 'the clear left rows of someone with no manager'::text;
  END IF;
  IF pg_temp.has_032() THEN
    IF pg_temp.cleared('c', 'rotations_cleared_at') IS DISTINCT FROM v_at THEN
      v_fail := v_fail || 'the clear time saved isn''t the one returned'::text;
    END IF;
    IF v_at IS DISTINCT FROM date_trunc('milliseconds', now()) THEN
      v_fail := v_fail || 'the clear time isn''t the server''s, to the millisecond'::text;
    END IF;
    IF pg_temp.cleared('c', 'projections_cleared_at') IS NOT NULL THEN
      v_fail := v_fail || 'the clear set the other type''s time'::text;
    END IF;
  END IF;

  -- ── Devices with rows from before the clear upload them: none come back, no error ──
  PERFORM pg_temp.act('c');
  PERFORM pg_temp.up('mine', 'c', false, v_old, v_old);              -- an edit waiting to upload
  PERFORM pg_temp.up('offline', 'c', false, v_old, v_old);           -- a row never uploaded
  PERFORM pg_temp.up('nullproj', 'c', NULL, v_old, v_old);           -- no is_projected value: confirmed
  PERFORM pg_temp.upload(jsonb_build_array(                          -- one batch, mixed
    pg_temp.row('b_stale', 'c', false, v_old, v_old),
    pg_temp.row('b_new', 'c', false, v_new, v_new),
    pg_temp.row('b_piece', 'c', false, v_old, v_new),
    pg_temp.row('b_made', 'c', false, v_new, v_old)));             -- made after it, older change time
  PERFORM pg_temp.act('p');
  PERFORM pg_temp.up('partners', 'c', false, v_old, v_old);          -- through the partner's sign-in
  PERFORM pg_temp.act('u');
  INSERT INTO rotations (id, user_id, start_date, end_date, rotation_type, crew_member, created_via, created_at, updated_at)
  VALUES (pg_temp.id('u_mgr'), pg_temp.id('u'), CURRENT_DATE + 40, CURRENT_DATE + 44, 'onboard', 'crew_a', 'manager', v_old, v_old)
  ON CONFLICT (id) DO NOTHING;                                      -- left by the clear: reported above
  PERFORM pg_temp.act('postgres');
  IF pg_temp.has('mine') THEN v_fail := v_fail || 'an upload put back a cleared row'::text; END IF;
  IF pg_temp.has('offline') THEN v_fail := v_fail || 'an upload added a row from before the clear'::text; END IF;
  IF pg_temp.has('nullproj') THEN v_fail := v_fail || 'an upload put back a row with no is_projected value'::text; END IF;
  IF pg_temp.has('b_stale') THEN v_fail := v_fail || 'a batch upload added a row from before the clear'::text; END IF;
  IF NOT pg_temp.has('b_new') OR NOT pg_temp.has('b_piece') OR NOT pg_temp.has('b_made') THEN
    v_fail := v_fail || 'a batch upload skipped a row from after the clear'::text;
  END IF;
  IF pg_temp.has('partners') THEN v_fail := v_fail || 'the partner put back a row from before the clear'::text; END IF;
  IF pg_temp.has('u_mgr') THEN v_fail := v_fail || 'someone with no manager put back a manager-marked row'::text; END IF;

  -- ── Everything else is saved as before ────────────────────────────────────
  PERFORM pg_temp.act('c');
  PERFORM pg_temp.up('new', 'c', false, v_new, v_new);               -- made after the clear
  PERFORM pg_temp.up('piece', 'c', false, v_old, v_new);             -- a piece of an older row, made after it
  PERFORM pg_temp.up('exact', 'c', false, v_at, v_at);               -- made at the clear time
  PERFORM pg_temp.up('guess', 'c', true, v_old, v_old, 43);          -- the other type, already here
  PERFORM pg_temp.up('guess2', 'c', true, v_old, v_old);             -- the other type, new
  PERFORM pg_temp.up('new', 'c', false, v_old, v_old, 43);           -- a row here, changed with a slow clock
  PERFORM pg_temp.act('p');
  PERFORM pg_temp.up('p_own2', 'p', false, v_old, v_old);            -- the partner's own row
  PERFORM pg_temp.act('o');
  PERFORM pg_temp.up('others', 'o', false, v_old, v_old);            -- someone who hasn't cleared
  PERFORM pg_temp.act('c', 'service_role');
  PERFORM pg_temp.up('svc', 'c', false, v_old, v_old);               -- the service role
  PERFORM pg_temp.act('m');
  v_mgr_row := manager_upsert_rotation(pg_temp.id('c'), CURRENT_DATE + 80, CURRENT_DATE + 85, 'onboard', 'crew_a');
  PERFORM pg_temp.act('postgres');
  IF NOT pg_temp.has('new') THEN v_fail := v_fail || 'a row made after the clear was skipped'::text; END IF;
  IF NOT pg_temp.has('piece') THEN v_fail := v_fail || 'a row changed after the clear was skipped'::text; END IF;
  IF NOT pg_temp.has('exact') THEN v_fail := v_fail || 'a row made at the clear time was skipped'::text; END IF;
  IF NOT pg_temp.has('guess2') THEN v_fail := v_fail || 'a row of the other type was skipped'::text; END IF;
  IF NOT pg_temp.has('p_own2') THEN v_fail := v_fail || 'the partner''s own row was skipped'::text; END IF;
  IF NOT pg_temp.has('others') THEN v_fail := v_fail || 'another person''s row was skipped'::text; END IF;
  IF NOT pg_temp.has('svc') THEN v_fail := v_fail || 'the service role''s row was skipped'::text; END IF;
  IF (SELECT end_date FROM rotations WHERE id = pg_temp.id('new')) IS DISTINCT FROM CURRENT_DATE + 43 THEN
    v_fail := v_fail || 'a change to a row on the server was skipped'::text;
  END IF;
  IF (SELECT end_date FROM rotations WHERE id = pg_temp.id('guess')) IS DISTINCT FROM CURRENT_DATE + 43 THEN
    v_fail := v_fail || 'a change to a row of the other type was skipped'::text;
  END IF;
  IF NOT EXISTS (SELECT 1 FROM rotations WHERE id = v_mgr_row) THEN
    v_fail := v_fail || 'the manager''s new row was skipped'::text;
  END IF;

  IF pg_temp.has_032() THEN
    -- ── Who can read a clear time ─────────────────────────────────────────────
    PERFORM pg_temp.act('c');
    IF pg_temp.clear_time('c', false) IS DISTINCT FROM v_at OR pg_temp.clear_time('c', true) IS NOT NULL THEN
      v_fail := v_fail || 'the person can''t read their clear times'::text;
    END IF;
    PERFORM pg_temp.act('p');
    IF pg_temp.clear_time('c', false) IS DISTINCT FROM v_at THEN
      v_fail := v_fail || 'the partner can''t read the clear time'::text;
    END IF;
    PERFORM pg_temp.act('o');
    IF pg_temp.clear_time('c', false) IS NOT NULL THEN
      v_fail := v_fail || 'someone else read the clear time'::text;
    END IF;

    -- ── Only the function sets the clear times ────────────────────────────────
    PERFORM pg_temp.act('c');
    UPDATE profiles SET rotations_cleared_at = NULL, projections_cleared_at = now() WHERE id = pg_temp.id('c');
    INSERT INTO profiles (id, settings, rotations_cleared_at) VALUES (pg_temp.id('c'), '{}', now() - interval '9 days')
      ON CONFLICT (id) DO UPDATE SET settings = EXCLUDED.settings, rotations_cleared_at = EXCLUDED.rotations_cleared_at;
    -- The crew app's settings upload still saves its settings
    INSERT INTO profiles (id, settings) VALUES (pg_temp.id('c'), '{"r96": true}')
      ON CONFLICT (id) DO UPDATE SET id = EXCLUDED.id, settings = EXCLUDED.settings;
    PERFORM pg_temp.act('postgres');
    IF pg_temp.cleared('c', 'rotations_cleared_at') IS DISTINCT FROM v_at
       OR pg_temp.cleared('c', 'projections_cleared_at') IS NOT NULL THEN
      v_fail := v_fail || 'a direct write changed a clear time'::text;
    END IF;
    IF (SELECT settings FROM profiles WHERE id = pg_temp.id('c')) IS DISTINCT FROM '{"r96": true}'::jsonb THEN
      v_fail := v_fail || 'the settings upload wasn''t saved'::text;
    END IF;

    -- ── Refused calls ─────────────────────────────────────────────────────────
    PERFORM pg_temp.act('c');
    BEGIN
      PERFORM public.clear_my_rotations(NULL);
      v_fail := v_fail || 'a clear ran with no type'::text;
    EXCEPTION WHEN insufficient_privilege THEN NULL;
    END;
    PERFORM set_config('request.jwt.claims', '', true);
    BEGIN
      PERFORM public.clear_my_rotations(false);
      v_fail := v_fail || 'a clear ran with nobody signed in'::text;
    EXCEPTION WHEN insufficient_privilege THEN NULL;
    END;

    -- ── Clearing projections uses its own time ───────────────────────────────
    PERFORM pg_temp.act('postgres');
    UPDATE profiles SET rotations_cleared_at = NULL WHERE id = pg_temp.id('c');
    PERFORM pg_temp.act('c');
    v_again := pg_temp.clear(true);
    PERFORM pg_temp.up('proj_stale', 'c', true, v_old, v_old);
    PERFORM pg_temp.up('conf_old', 'c', false, v_old, v_old);
    PERFORM pg_temp.up('null_old', 'c', NULL, v_old, v_old);
    PERFORM pg_temp.act('postgres');
    IF pg_temp.has('guess') OR pg_temp.has('guess2') THEN v_fail := v_fail || 'clearing projections left one'::text; END IF;
    IF NOT pg_temp.has('new') THEN v_fail := v_fail || 'clearing projections removed a confirmed row'::text; END IF;
    IF pg_temp.cleared('c', 'projections_cleared_at') IS DISTINCT FROM v_again
       OR pg_temp.cleared('c', 'rotations_cleared_at') IS NOT NULL THEN
      v_fail := v_fail || 'clearing projections saved the wrong times'::text;
    END IF;
    IF pg_temp.has('proj_stale') THEN v_fail := v_fail || 'an upload added a projection from before its clear'::text; END IF;
    IF NOT pg_temp.has('conf_old') OR NOT pg_temp.has('null_old') THEN
      v_fail := v_fail || 'the projections'' clear time skipped a confirmed row'::text;
    END IF;

    -- ── A later clear never moves the time back, and only clears the caller's rows ──
    UPDATE profiles SET rotations_cleared_at = v_far WHERE id = pg_temp.id('c');
    PERFORM pg_temp.act('c');
    v_again := pg_temp.clear(false);
    PERFORM pg_temp.act('postgres');
    IF v_again IS DISTINCT FROM v_far OR pg_temp.cleared('c', 'rotations_cleared_at') IS DISTINCT FROM v_far THEN
      v_fail := v_fail || 'a later clear moved the time back'::text;
    END IF;
    UPDATE profiles SET projections_cleared_at = v_far WHERE id = pg_temp.id('c');
    PERFORM pg_temp.act('c');
    v_again := pg_temp.clear(true);
    PERFORM pg_temp.act('postgres');
    IF v_again IS DISTINCT FROM v_far OR pg_temp.cleared('c', 'projections_cleared_at') IS DISTINCT FROM v_far THEN
      v_fail := v_fail || 'a later clear of projections moved the time back'::text;
    END IF;
    IF NOT pg_temp.has('others') OR NOT pg_temp.has('p_own') OR NOT pg_temp.has('p_own2') THEN
      v_fail := v_fail || 'a clear removed another person''s row'::text;
    END IF;

    -- ── A new profile written directly starts with no clear times ────────────
    DELETE FROM profiles WHERE id = pg_temp.id('o');
    PERFORM pg_temp.act('o');
    INSERT INTO profiles (id, rotations_cleared_at, projections_cleared_at) VALUES (pg_temp.id('o'), now(), now());
    PERFORM pg_temp.act('postgres');
    IF NOT EXISTS (SELECT 1 FROM profiles WHERE id = pg_temp.id('o')) THEN
      v_fail := v_fail || 'a new profile wasn''t saved'::text;
    ELSIF pg_temp.cleared('o', 'rotations_cleared_at') IS NOT NULL
       OR pg_temp.cleared('o', 'projections_cleared_at') IS NOT NULL THEN
      v_fail := v_fail || 'a new profile was saved with a clear time'::text;
    END IF;
  END IF;

  PERFORM pg_temp.act('postgres');
  DELETE FROM rotations WHERE user_id = ANY (v_users);
  DELETE FROM rotation_audit WHERE user_id = ANY (v_users);
  DELETE FROM partnerships WHERE inviter_id = pg_temp.id('c');
  DELETE FROM crew_assignments WHERE position_id = v_pos;
  DELETE FROM crew_positions WHERE id = v_pos;
  DELETE FROM vessels WHERE id = v_vessel;
  DELETE FROM org_memberships WHERE org_id = v_org;
  DELETE FROM organizations WHERE id = v_org;
  DELETE FROM auth.users WHERE id = ANY (v_users);

  IF cardinality(v_fail) > 0 THEN
    RAISE EXCEPTION 'R9-6 FIXTURE FAILED: %', array_to_string(v_fail, '; ');
  END IF;
  RAISE NOTICE 'R9-6 PASSED: rows cleared by Reset All stay cleared';
END $$;
SELECT 'R96_OK';
SQL

# ---------------------------------------------------------------------------
# X-06 Fixture: only roles held while accepted count (033)
#
# A role that ended before the person accepted gives their managers nothing: not in the
# vessel schedule, and not in what's kept when they're removed. That covers roles from
# while an invite was pending, and from before a declined invite was sent again. Roles
# that ran on or after the day they accepted count, a role that ended that very day
# included, and a role still running that day counts in full. Someone who accepts and is removed on the same day (UTC) keeps nothing.
# ---------------------------------------------------------------------------
echo "==> Running X-06 fixture (only roles held while accepted count)..."

run_fixture "X-06" X06_OK "only roles held while accepted count" <<'SQL'
BEGIN;
CREATE TEMP TABLE x06_failed (ord SERIAL, label TEXT, detail TEXT);

CREATE FUNCTION pg_temp.id(p TEXT) RETURNS UUID LANGUAGE sql IMMUTABLE AS
$$ SELECT md5('x06-' || p)::uuid $$;

CREATE FUNCTION pg_temp.as_user(p TEXT) RETURNS VOID LANGUAGE plpgsql AS $$
BEGIN
  PERFORM set_config('request.jwt.claims', json_build_object('sub', pg_temp.id(p))::text, true);
  PERFORM set_config('role', 'authenticated', true);
END $$;

CREATE FUNCTION pg_temp.as_admin() RETURNS VOID LANGUAGE plpgsql AS $$
BEGIN
  PERFORM set_config('role', 'postgres', true);
END $$;

CREATE FUNCTION pg_temp.ok(p_label TEXT, p_pass BOOLEAN) RETURNS VOID LANGUAGE plpgsql AS $$
BEGIN
  IF p_pass IS NOT TRUE THEN RAISE EXCEPTION '%', p_label; END IF;
END $$;

-- A rotation the person wrote themselves, p_written days ago
CREATE FUNCTION pg_temp.rot(p TEXT, p_user TEXT, p_from INT, p_to INT, p_written INT) RETURNS VOID
LANGUAGE plpgsql AS $$
BEGIN
  PERFORM pg_temp.as_user(p_user);
  INSERT INTO public.rotations (id, user_id, start_date, end_date, rotation_type, crew_member, is_projected)
  VALUES (pg_temp.id(p), pg_temp.id(p_user), CURRENT_DATE + p_from, CURRENT_DATE + p_to, 'onboard', 'crew_a', false);
  PERFORM pg_temp.as_admin();
  UPDATE public.rotation_audit SET created_at = now() - make_interval(days => p_written)
   WHERE rotation_id = pg_temp.id(p);
END $$;

-- What the manager sees in the vessel schedule
CREATE FUNCTION pg_temp.shown(p TEXT) RETURNS BOOLEAN LANGUAGE plpgsql AS $$
DECLARE v_shown BOOLEAN;
BEGIN
  PERFORM pg_temp.as_user('m');
  v_shown := EXISTS (SELECT 1 FROM public.get_vessel_rotations(pg_temp.id('v'), CURRENT_DATE - 400, CURRENT_DATE + 30)
                      WHERE rotation_id = pg_temp.id(p));
  PERFORM pg_temp.as_admin();
  RETURN v_shown;
END $$;

-- Each case is recorded, not raised, so every case is reported
CREATE FUNCTION pg_temp.expect(p_label TEXT, p_body TEXT) RETURNS VOID LANGUAGE plpgsql AS $$
BEGIN
  BEGIN
    EXECUTE 'DO $case$ ' || p_body || ' $case$';
    RAISE EXCEPTION 'undo the case' USING ERRCODE = 'X06OK';
  EXCEPTION WHEN OTHERS THEN
    IF SQLSTATE <> 'X06OK' THEN
      INSERT INTO x06_failed (label, detail) VALUES (p_label, SQLSTATE || ' ' || SQLERRM);
    END IF;
  END;
END $$;

-- m manages the vessel. a and b were pending and f is pending. c and d accepted 60 days
-- ago. e accepts today. n and o accepted 60 days ago, and their roles ended that day (UTC).
DO $$
DECLARE v_id UUID; v_version UUID; v_who TEXT;
BEGIN
  INSERT INTO auth.users (id, email, encrypted_password, email_confirmed_at, created_at, updated_at, raw_app_meta_data, raw_user_meta_data, aud, role)
  SELECT pg_temp.id(n), 'x06-' || n || '-test@example.com', 'x', now(), now(), now(), '{}', '{}', 'authenticated', 'authenticated'
  FROM unnest(ARRAY['m', 'a', 'b', 'c', 'd', 'e', 'f', 'n', 'o']) n;
  INSERT INTO organizations (id, name, created_by) VALUES (pg_temp.id('org'), 'X06 Org', pg_temp.id('m'));
  INSERT INTO org_memberships (org_id, user_id, role, accepted_at) VALUES
    (pg_temp.id('org'), pg_temp.id('m'), 'manager', now() - interval '400 days'),
    (pg_temp.id('org'), pg_temp.id('a'), 'crew', NULL),
    (pg_temp.id('org'), pg_temp.id('b'), 'crew', NULL),
    (pg_temp.id('org'), pg_temp.id('c'), 'crew', now() - interval '60 days'),
    (pg_temp.id('org'), pg_temp.id('d'), 'crew', now() - interval '60 days'),
    (pg_temp.id('org'), pg_temp.id('e'), 'crew', now()),
    (pg_temp.id('org'), pg_temp.id('f'), 'crew', NULL),
    (pg_temp.id('org'), pg_temp.id('n'), 'crew', now() - interval '60 days'),
    (pg_temp.id('org'), pg_temp.id('o'), 'crew', now() - interval '60 days');
  INSERT INTO vessels (id, org_id, name) VALUES (pg_temp.id('v'), pg_temp.id('org'), 'X06 Vessel');
  INSERT INTO crew_positions (id, vessel_id, title)
  SELECT pg_temp.id(n), pg_temp.id('v'), 'X06 ' || n FROM unnest(ARRAY['pa', 'pb', 'pc', 'pc2', 'pd', 'pe', 'pf', 'pn', 'po']) n;
  INSERT INTO crew_assignments (id, position_id, user_id, start_date, end_date) VALUES
    (pg_temp.id('role_a'), pg_temp.id('pa'), pg_temp.id('a'), CURRENT_DATE - 200, CURRENT_DATE - 100),
    (pg_temp.id('role_b'), pg_temp.id('pb'), pg_temp.id('b'), CURRENT_DATE - 50, NULL),
    (pg_temp.id('role_c_old'), pg_temp.id('pc'), pg_temp.id('c'), CURRENT_DATE - 200, CURRENT_DATE - 100),
    (pg_temp.id('role_c'), pg_temp.id('pc2'), pg_temp.id('c'), CURRENT_DATE - 90, NULL),
    (pg_temp.id('role_d'), pg_temp.id('pd'), pg_temp.id('d'), CURRENT_DATE - 100, CURRENT_DATE - 10),
    (pg_temp.id('role_e'), pg_temp.id('pe'), pg_temp.id('e'), CURRENT_DATE - 50, NULL),
    (pg_temp.id('role_f'), pg_temp.id('pf'), pg_temp.id('f'), CURRENT_DATE - 50, NULL);
  INSERT INTO crew_assignments (id, position_id, user_id, start_date, end_date)
  SELECT pg_temp.id('role_' || w), pg_temp.id('p' || w), m.user_id, CURRENT_DATE - 100, (m.accepted_at AT TIME ZONE 'UTC')::date
    FROM unnest(ARRAY['n', 'o']) w JOIN org_memberships m ON m.user_id = pg_temp.id(w);
  PERFORM pg_temp.rot('rot_a', 'a', -150, -140, 160);
  PERFORM pg_temp.rot('rot_b', 'b', -40, -30, 45);
  PERFORM pg_temp.rot('rot_c_old', 'c', -150, -140, 160);
  PERFORM pg_temp.rot('rot_c', 'c', -50, -40, 55);
  PERFORM pg_temp.rot('rot_d', 'd', -30, -20, 25);
  PERFORM pg_temp.rot('rot_e', 'e', -40, -30, 45);
  PERFORM pg_temp.rot('rot_f', 'f', -40, -30, 45);
  PERFORM pg_temp.rot('rot_n', 'n', -80, -70, 85);
  PERFORM pg_temp.rot('rot_o', 'o', -80, -70, 85);

  -- a and f accept today
  FOREACH v_who IN ARRAY ARRAY['a', 'f'] LOOP
    SELECT m.id, m.invite_version INTO v_id, v_version FROM org_memberships m
     WHERE m.org_id = pg_temp.id('org') AND m.user_id = pg_temp.id(v_who);
    PERFORM pg_temp.as_user(v_who);
    PERFORM pg_temp.ok('accepting failed', public.respond_to_org_invite(v_id, v_version, true) = 'accepted');
    PERFORM pg_temp.as_admin();
  END LOOP;

  -- b declines, which ends their role yesterday. m invites them again and they accept.
  SELECT m.id, m.invite_version INTO v_id, v_version FROM org_memberships m
   WHERE m.org_id = pg_temp.id('org') AND m.user_id = pg_temp.id('b');
  PERFORM pg_temp.as_user('b');
  PERFORM pg_temp.ok('declining failed', public.respond_to_org_invite(v_id, v_version, false) = 'declined');
  PERFORM pg_temp.as_user('m');
  INSERT INTO org_memberships (org_id, user_id, role) VALUES (pg_temp.id('org'), pg_temp.id('b'), 'crew');
  PERFORM pg_temp.as_admin();
  SELECT m.id, m.invite_version INTO v_id, v_version FROM org_memberships m
   WHERE m.org_id = pg_temp.id('org') AND m.user_id = pg_temp.id('b');
  PERFORM pg_temp.as_user('b');
  PERFORM pg_temp.ok('accepting again failed', public.respond_to_org_invite(v_id, v_version, true) = 'accepted');

  -- m removes c, e and o
  PERFORM pg_temp.as_user('m');
  DELETE FROM org_memberships WHERE org_id = pg_temp.id('org') AND user_id IN (pg_temp.id('c'), pg_temp.id('e'), pg_temp.id('o'));
  PERFORM pg_temp.as_admin();
  PERFORM pg_temp.ok('b''s role wasn''t ended when they declined',
    (SELECT end_date FROM crew_assignments WHERE id = pg_temp.id('role_b')) = CURRENT_DATE - 1);
END $$;

SELECT pg_temp.expect('a role that ended before they accepted isn''t shown', $b$
BEGIN
  PERFORM pg_temp.ok('the rotation from while they were pending is shown', NOT pg_temp.shown('rot_a'));
END $b$);

SELECT pg_temp.expect('a role from before a declined invite isn''t shown after they accept again', $b$
BEGIN
  PERFORM pg_temp.ok('the rotation from before they declined is shown', NOT pg_temp.shown('rot_b'));
END $b$);

SELECT pg_temp.expect('a removed person''s role from before they accepted isn''t kept', $b$
BEGIN
  PERFORM pg_temp.ok('the rotation from before they accepted is shown', NOT pg_temp.shown('rot_c_old'));
  PERFORM pg_temp.ok('the rotation from while they were accepted isn''t shown', pg_temp.shown('rot_c'));
  PERFORM pg_temp.ok('what''s kept isn''t just the role from while they were accepted',
    (SELECT array_agg(k.assignment_id) FROM removed_crew_history k
       JOIN crew_assignments ca ON ca.id = k.assignment_id WHERE ca.user_id = pg_temp.id('c'))
    = ARRAY[pg_temp.id('role_c')]);
END $b$);

SELECT pg_temp.expect('a role that ended after they accepted is still shown', $b$
BEGIN
  PERFORM pg_temp.ok('the rotation isn''t shown', pg_temp.shown('rot_d'));
END $b$);

SELECT pg_temp.expect('a role that ended on the day they accepted is still shown', $b$
BEGIN
  PERFORM pg_temp.ok('the rotation isn''t shown', pg_temp.shown('rot_n'));
END $b$);

SELECT pg_temp.expect('a removed person''s role that ended on the day they accepted is kept', $b$
BEGIN
  PERFORM pg_temp.ok('the role wasn''t kept', EXISTS (
    SELECT 1 FROM removed_crew_history WHERE assignment_id = pg_temp.id('role_o')));
  PERFORM pg_temp.ok('the rotation isn''t shown', pg_temp.shown('rot_o'));
END $b$);

SELECT pg_temp.expect('a role still running when they accept counts in full', $b$
BEGIN
  PERFORM pg_temp.ok('the rotation from before they accepted isn''t shown', pg_temp.shown('rot_f'));
END $b$);

SELECT pg_temp.expect('someone accepted and removed on the same day keeps nothing', $b$
BEGIN
  PERFORM pg_temp.ok('a role was kept', NOT EXISTS (
    SELECT 1 FROM removed_crew_history WHERE assignment_id = pg_temp.id('role_e')));
  PERFORM pg_temp.ok('their rotation is shown', NOT pg_temp.shown('rot_e'));
END $b$);

DO $$
BEGIN
  IF EXISTS (SELECT 1 FROM x06_failed) THEN
    RAISE EXCEPTION 'X-06 FIXTURE FAILED:%', (SELECT string_agg(E'\n  - ' || label || ': ' || detail, '' ORDER BY ord) FROM x06_failed);
  END IF;
END $$;
ROLLBACK;
SELECT 'X06_OK';
SQL

# ---------------------------------------------------------------------------
# X-07 Fixture: an ended role's end date only moves earlier (033)
#
# Once a role has ended, apps can't reopen it: its end date can stay or move earlier, and
# anything else raises RT410. A current role can still be ended, moved or cleared, and an
# ended role that isn't kept can still be deleted. Bringing someone back takes a new role.
# The database's own functions and the service role aren't limited.
# ---------------------------------------------------------------------------
echo "==> Running X-07 fixture (ended roles can't be reopened)..."

run_fixture "X-07" X07_OK "an ended role's end date only moves earlier" <<'SQL'
BEGIN;
CREATE TEMP TABLE x07_failed (ord SERIAL, label TEXT, detail TEXT);

CREATE FUNCTION pg_temp.id(p TEXT) RETURNS UUID LANGUAGE sql IMMUTABLE AS
$$ SELECT md5('x07-' || p)::uuid $$;

CREATE FUNCTION pg_temp.as_user(p TEXT) RETURNS VOID LANGUAGE plpgsql AS $$
BEGIN
  PERFORM set_config('request.jwt.claims', json_build_object('sub', pg_temp.id(p))::text, true);
  PERFORM set_config('role', 'authenticated', true);
END $$;

CREATE FUNCTION pg_temp.as_admin() RETURNS VOID LANGUAGE plpgsql AS $$
BEGIN
  PERFORM set_config('role', 'postgres', true);
END $$;

CREATE FUNCTION pg_temp.ok(p_label TEXT, p_pass BOOLEAN) RETURNS VOID LANGUAGE plpgsql AS $$
BEGIN
  IF p_pass IS NOT TRUE THEN RAISE EXCEPTION '%', p_label; END IF;
END $$;

-- The SQLSTATE a statement raises, or 'ok'
CREATE FUNCTION pg_temp.code(p_sql TEXT) RETURNS TEXT LANGUAGE plpgsql AS $$
BEGIN
  EXECUTE p_sql;
  RETURN 'ok';
EXCEPTION WHEN OTHERS THEN
  RETURN SQLSTATE;
END $$;

-- Sets a role's end date, and returns the SQLSTATE or the number of rows changed
CREATE FUNCTION pg_temp.set_end(p_role TEXT, p_end DATE) RETURNS TEXT LANGUAGE plpgsql AS $$
DECLARE v_rows INT;
BEGIN
  UPDATE public.crew_assignments SET end_date = p_end WHERE id = pg_temp.id(p_role);
  GET DIAGNOSTICS v_rows = ROW_COUNT;
  RETURN v_rows::text;
EXCEPTION WHEN OTHERS THEN
  RETURN SQLSTATE;
END $$;

CREATE FUNCTION pg_temp.end_of(p_role TEXT) RETURNS DATE LANGUAGE sql AS
$$ SELECT end_date FROM public.crew_assignments WHERE id = pg_temp.id(p_role) $$;

CREATE FUNCTION pg_temp.expect(p_label TEXT, p_body TEXT) RETURNS VOID LANGUAGE plpgsql AS $$
BEGIN
  BEGIN
    EXECUTE 'DO $case$ ' || p_body || ' $case$';
    RAISE EXCEPTION 'undo the case' USING ERRCODE = 'X07OK';
  EXCEPTION WHEN OTHERS THEN
    IF SQLSTATE <> 'X07OK' THEN
      INSERT INTO x07_failed (label, detail) VALUES (p_label, SQLSTATE || ' ' || SQLERRM);
    END IF;
  END;
END $$;

-- m manages the vessel. e's role ended 5 days ago and f's is current. Both accepted 60
-- days ago and are still members.
DO $$
BEGIN
  INSERT INTO auth.users (id, email, encrypted_password, email_confirmed_at, created_at, updated_at, raw_app_meta_data, raw_user_meta_data, aud, role)
  SELECT pg_temp.id(n), 'x07-' || n || '-test@example.com', 'x', now(), now(), now(), '{}', '{}', 'authenticated', 'authenticated'
  FROM unnest(ARRAY['m', 'e', 'f']) n;
  INSERT INTO organizations (id, name, created_by) VALUES (pg_temp.id('org'), 'X07 Org', pg_temp.id('m'));
  INSERT INTO org_memberships (org_id, user_id, role, accepted_at) VALUES
    (pg_temp.id('org'), pg_temp.id('m'), 'manager', now() - interval '400 days'),
    (pg_temp.id('org'), pg_temp.id('e'), 'crew', now() - interval '60 days'),
    (pg_temp.id('org'), pg_temp.id('f'), 'crew', now() - interval '60 days');
  INSERT INTO vessels (id, org_id, name) VALUES (pg_temp.id('v'), pg_temp.id('org'), 'X07 Vessel');
  INSERT INTO crew_positions (id, vessel_id, title)
  SELECT pg_temp.id(n), pg_temp.id('v'), 'X07 ' || n FROM unnest(ARRAY['pe', 'pe2', 'pf']) n;
  INSERT INTO crew_assignments (id, position_id, user_id, start_date, end_date) VALUES
    (pg_temp.id('role_e'), pg_temp.id('pe'), pg_temp.id('e'), CURRENT_DATE - 50, CURRENT_DATE - 5),
    (pg_temp.id('role_f'), pg_temp.id('pf'), pg_temp.id('f'), CURRENT_DATE - 20, NULL);
END $$;

SELECT pg_temp.expect('a manager can''t reopen an ended role', $b$
DECLARE v TEXT;
BEGIN
  PERFORM pg_temp.as_user('m');
  v := pg_temp.set_end('role_e', NULL);
  PERFORM pg_temp.ok('clearing its end date gave ' || v, v = 'RT410');
  v := pg_temp.set_end('role_e', CURRENT_DATE + 3);
  PERFORM pg_temp.ok('moving its end date past today gave ' || v, v = 'RT410');
  v := pg_temp.set_end('role_e', CURRENT_DATE - 2);
  PERFORM pg_temp.ok('moving its end date later gave ' || v, v = 'RT410');
  PERFORM pg_temp.ok('the manager has access again', NOT public.is_manager_of_user(pg_temp.id('e')));
  PERFORM pg_temp.as_admin();
  PERFORM pg_temp.ok('its end date changed', pg_temp.end_of('role_e') = CURRENT_DATE - 5);
END $b$);

SELECT pg_temp.expect('an ended role''s end date can move earlier', $b$
DECLARE v TEXT;
BEGIN
  PERFORM pg_temp.as_user('m');
  v := pg_temp.set_end('role_e', CURRENT_DATE - 5);
  PERFORM pg_temp.ok('keeping its end date gave ' || v, v = '1');
  v := pg_temp.set_end('role_e', CURRENT_DATE - 7);
  PERFORM pg_temp.ok('moving its end date earlier gave ' || v, v = '1');
  PERFORM pg_temp.as_admin();
  PERFORM pg_temp.ok('its end date didn''t move', pg_temp.end_of('role_e') = CURRENT_DATE - 7);
END $b$);

SELECT pg_temp.expect('a current role can be ended, moved and cleared until it has ended', $b$
DECLARE v TEXT;
BEGIN
  PERFORM pg_temp.as_user('m');
  v := pg_temp.set_end('role_f', CURRENT_DATE + 30);
  PERFORM pg_temp.ok('setting a future end date gave ' || v, v = '1');
  v := pg_temp.set_end('role_f', NULL);
  PERFORM pg_temp.ok('clearing a future end date gave ' || v, v = '1');
  v := pg_temp.set_end('role_f', CURRENT_DATE);
  PERFORM pg_temp.ok('ending it today gave ' || v, v = '1');
  v := pg_temp.set_end('role_f', NULL);
  PERFORM pg_temp.ok('clearing an end date of today gave ' || v, v = '1');
  v := pg_temp.set_end('role_f', CURRENT_DATE - 1);
  PERFORM pg_temp.ok('ending it yesterday gave ' || v, v = '1');
  v := pg_temp.set_end('role_f', NULL);
  PERFORM pg_temp.ok('reopening it once it had ended gave ' || v, v = 'RT410');
  PERFORM pg_temp.as_admin();
  PERFORM pg_temp.ok('its end date isn''t yesterday', pg_temp.end_of('role_f') = CURRENT_DATE - 1);
END $b$);

SELECT pg_temp.expect('an ended role that isn''t kept can be deleted', $b$
DECLARE v_rows INT;
BEGIN
  PERFORM pg_temp.as_user('m');
  DELETE FROM crew_assignments WHERE id = pg_temp.id('role_e');
  GET DIAGNOSTICS v_rows = ROW_COUNT;
  PERFORM pg_temp.ok('the role wasn''t deleted', v_rows = 1);
END $b$);

SELECT pg_temp.expect('a manager brings someone back with a new role', $b$
BEGIN
  PERFORM pg_temp.as_user('m');
  INSERT INTO crew_assignments (position_id, user_id, start_date)
  VALUES (pg_temp.id('pe2'), pg_temp.id('e'), CURRENT_DATE);
  PERFORM pg_temp.ok('the new role gives no access', public.is_manager_of_user(pg_temp.id('e')));
END $b$);

SELECT pg_temp.expect('the database and the service role aren''t limited', $b$
DECLARE v TEXT;
BEGIN
  PERFORM pg_temp.as_admin();
  v := pg_temp.set_end('role_e', NULL);
  PERFORM pg_temp.ok('the database owner reopening it gave ' || v, v = '1');
  UPDATE crew_assignments SET end_date = CURRENT_DATE - 5 WHERE id = pg_temp.id('role_e');
  PERFORM set_config('role', 'service_role', true);
  v := pg_temp.set_end('role_e', CURRENT_DATE + 1);
  PERFORM pg_temp.ok('the service role reopening it gave ' || v, v = '1');
  PERFORM pg_temp.as_admin();
END $b$);

DO $$
BEGIN
  IF EXISTS (SELECT 1 FROM x07_failed) THEN
    RAISE EXCEPTION 'X-07 FIXTURE FAILED:%', (SELECT string_agg(E'\n  - ' || label || ': ' || detail, '' ORDER BY ord) FROM x07_failed);
  END IF;
END $$;
ROLLBACK;
SELECT 'X07_OK';
SQL

# ---------------------------------------------------------------------------
# X-08 Fixture: kept roles and their positions stay (033)
#
# A role kept after its person was removed (025, 030) can't be deleted or have its end
# date changed through the API (RT412), and neither can its position be deleted. A
# vessel's organisation and a position's vessel can't be changed through the API (42501).
# Deleting the organisation or the person's account still removes everything, because
# those deletes cascade as the database. The guard functions can't be called directly.
# ---------------------------------------------------------------------------
echo "==> Running X-08 fixture (kept roles and their positions stay)..."

run_fixture "X-08" X08_OK "kept roles and their positions stay" <<'SQL'
BEGIN;
CREATE TEMP TABLE x08_failed (ord SERIAL, label TEXT, detail TEXT);

CREATE FUNCTION pg_temp.id(p TEXT) RETURNS UUID LANGUAGE sql IMMUTABLE AS
$$ SELECT md5('x08-' || p)::uuid $$;

CREATE FUNCTION pg_temp.as_user(p TEXT) RETURNS VOID LANGUAGE plpgsql AS $$
BEGIN
  PERFORM set_config('request.jwt.claims', json_build_object('sub', pg_temp.id(p))::text, true);
  PERFORM set_config('role', 'authenticated', true);
END $$;

CREATE FUNCTION pg_temp.as_admin() RETURNS VOID LANGUAGE plpgsql AS $$
BEGIN
  PERFORM set_config('role', 'postgres', true);
END $$;

CREATE FUNCTION pg_temp.ok(p_label TEXT, p_pass BOOLEAN) RETURNS VOID LANGUAGE plpgsql AS $$
BEGIN
  IF p_pass IS NOT TRUE THEN RAISE EXCEPTION '%', p_label; END IF;
END $$;

-- Runs a statement, and returns the SQLSTATE or the number of rows changed
CREATE FUNCTION pg_temp.run(p_sql TEXT) RETURNS TEXT LANGUAGE plpgsql AS $$
DECLARE v_rows INT;
BEGIN
  EXECUTE p_sql;
  GET DIAGNOSTICS v_rows = ROW_COUNT;
  RETURN v_rows::text;
EXCEPTION WHEN OTHERS THEN
  RETURN SQLSTATE;
END $$;

CREATE FUNCTION pg_temp.has(p_table TEXT, p TEXT) RETURNS BOOLEAN LANGUAGE plpgsql AS $$
DECLARE v BOOLEAN;
BEGIN
  EXECUTE format('SELECT EXISTS (SELECT 1 FROM public.%I WHERE id = %L)', p_table, pg_temp.id(p)) INTO v;
  RETURN v;
END $$;

CREATE FUNCTION pg_temp.kept(p TEXT) RETURNS BOOLEAN LANGUAGE sql AS
$$ SELECT EXISTS (SELECT 1 FROM public.removed_crew_history WHERE assignment_id = pg_temp.id(p)) $$;

CREATE FUNCTION pg_temp.shown(p TEXT) RETURNS BOOLEAN LANGUAGE plpgsql AS $$
DECLARE v_shown BOOLEAN;
BEGIN
  PERFORM pg_temp.as_user('m');
  v_shown := EXISTS (SELECT 1 FROM public.get_vessel_rotations(pg_temp.id('v'), CURRENT_DATE - 400, CURRENT_DATE + 30)
                      WHERE rotation_id = pg_temp.id(p));
  PERFORM pg_temp.as_admin();
  RETURN v_shown;
END $$;

CREATE FUNCTION pg_temp.expect(p_label TEXT, p_body TEXT) RETURNS VOID LANGUAGE plpgsql AS $$
BEGIN
  BEGIN
    EXECUTE 'DO $case$ ' || p_body || ' $case$';
    RAISE EXCEPTION 'undo the case' USING ERRCODE = 'X08OK';
  EXCEPTION WHEN OTHERS THEN
    IF SQLSTATE <> 'X08OK' THEN
      INSERT INTO x08_failed (label, detail) VALUES (p_label, SQLSTATE || ' ' || SQLERRM);
    END IF;
  END;
END $$;

-- m manages the vessel, and va is its vessel admin. g and k accepted 60 days ago; m
-- removes g, whose role is kept. k is still a member, with an ended role in another
-- position. m also manages org2, and org3, where t's role is kept.
DO $$
BEGIN
  INSERT INTO auth.users (id, email, encrypted_password, email_confirmed_at, created_at, updated_at, raw_app_meta_data, raw_user_meta_data, aud, role)
  SELECT pg_temp.id(n), 'x08-' || n || '-test@example.com', 'x', now(), now(), now(), '{}', '{}', 'authenticated', 'authenticated'
  FROM unnest(ARRAY['m', 'va', 'g', 'k', 't']) n;
  INSERT INTO organizations (id, name, created_by) VALUES
    (pg_temp.id('org'), 'X08 Org', pg_temp.id('m')),
    (pg_temp.id('org2'), 'X08 Org Two', pg_temp.id('m')),
    (pg_temp.id('org3'), 'X08 Org Three', pg_temp.id('m'));
  INSERT INTO org_memberships (org_id, user_id, role, accepted_at) VALUES
    (pg_temp.id('org'), pg_temp.id('m'), 'manager', now() - interval '400 days'),
    (pg_temp.id('org'), pg_temp.id('va'), 'vessel_admin', now() - interval '400 days'),
    (pg_temp.id('org2'), pg_temp.id('m'), 'manager', now() - interval '400 days'),
    (pg_temp.id('org'), pg_temp.id('g'), 'crew', now() - interval '60 days'),
    (pg_temp.id('org'), pg_temp.id('k'), 'crew', now() - interval '60 days'),
    (pg_temp.id('org3'), pg_temp.id('m'), 'manager', now() - interval '400 days'),
    (pg_temp.id('org3'), pg_temp.id('t'), 'crew', now() - interval '60 days');
  INSERT INTO vessels (id, org_id, name) VALUES
    (pg_temp.id('v'), pg_temp.id('org'), 'X08 Vessel'),
    (pg_temp.id('v2'), pg_temp.id('org2'), 'X08 Vessel Two'),
    (pg_temp.id('v3'), pg_temp.id('org3'), 'X08 Vessel Three');
  INSERT INTO crew_positions (id, vessel_id, title) VALUES
    (pg_temp.id('pos_g'), pg_temp.id('v'), 'X08 Deck'),
    (pg_temp.id('pos_free'), pg_temp.id('v'), 'X08 Purser'),
    (pg_temp.id('pos_t'), pg_temp.id('v3'), 'X08 Deck Three');
  INSERT INTO crew_assignments (id, position_id, user_id, start_date, end_date) VALUES
    (pg_temp.id('role_g'), pg_temp.id('pos_g'), pg_temp.id('g'), CURRENT_DATE - 50, NULL),
    (pg_temp.id('role_k'), pg_temp.id('pos_free'), pg_temp.id('k'), CURRENT_DATE - 50, CURRENT_DATE - 20),
    (pg_temp.id('role_t'), pg_temp.id('pos_t'), pg_temp.id('t'), CURRENT_DATE - 50, NULL);

  PERFORM pg_temp.as_user('g');
  INSERT INTO rotations (id, user_id, start_date, end_date, rotation_type, crew_member, is_projected)
  VALUES (pg_temp.id('rot_g'), pg_temp.id('g'), CURRENT_DATE - 40, CURRENT_DATE - 30, 'onboard', 'crew_a', false);
  PERFORM pg_temp.as_admin();
  UPDATE rotation_audit SET created_at = now() - interval '45 days' WHERE rotation_id = pg_temp.id('rot_g');

  PERFORM pg_temp.as_user('m');
  DELETE FROM org_memberships WHERE org_id = pg_temp.id('org') AND user_id = pg_temp.id('g');
  DELETE FROM org_memberships WHERE org_id = pg_temp.id('org3') AND user_id = pg_temp.id('t');
  PERFORM pg_temp.as_admin();
  PERFORM pg_temp.ok('the removed person''s role wasn''t kept', pg_temp.kept('role_g') AND pg_temp.kept('role_t'));
END $$;

SELECT pg_temp.expect('a kept role can''t be deleted or have its end date changed', $b$
DECLARE v TEXT;
BEGIN
  PERFORM pg_temp.as_user('m');
  v := pg_temp.run(format('DELETE FROM public.crew_assignments WHERE id = %L', pg_temp.id('role_g')));
  PERFORM pg_temp.ok('deleting it gave ' || v, v = 'RT412');
  v := pg_temp.run(format('UPDATE public.crew_assignments SET end_date = CURRENT_DATE - 5 WHERE id = %L', pg_temp.id('role_g')));
  PERFORM pg_temp.ok('moving its end date earlier gave ' || v, v = 'RT412');
  v := pg_temp.run(format('UPDATE public.crew_assignments SET end_date = CURRENT_DATE + 5 WHERE id = %L', pg_temp.id('role_g')));
  PERFORM pg_temp.ok('moving its end date later gave ' || v, v = 'RT412');
  v := pg_temp.run(format('UPDATE public.crew_assignments SET end_date = NULL WHERE id = %L', pg_temp.id('role_g')));
  PERFORM pg_temp.ok('clearing its end date gave ' || v, v = 'RT412');
  PERFORM pg_temp.as_admin();
  PERFORM pg_temp.ok('the role, what''s kept or the rotation is gone',
    pg_temp.has('crew_assignments', 'role_g') AND pg_temp.kept('role_g') AND pg_temp.has('rotations', 'rot_g'));
  PERFORM pg_temp.ok('its end date changed',
    (SELECT end_date FROM crew_assignments WHERE id = pg_temp.id('role_g')) = CURRENT_DATE - 1);
  PERFORM pg_temp.ok('the kept rotation isn''t shown', pg_temp.shown('rot_g'));
END $b$);

SELECT pg_temp.expect('a vessel admin can''t delete or change a kept role or its position', $b$
DECLARE v TEXT;
BEGIN
  PERFORM pg_temp.as_user('va');
  v := pg_temp.run(format('DELETE FROM public.crew_assignments WHERE id = %L', pg_temp.id('role_g')));
  PERFORM pg_temp.ok('deleting the role gave ' || v, v = 'RT412');
  v := pg_temp.run(format('UPDATE public.crew_assignments SET end_date = CURRENT_DATE - 5 WHERE id = %L', pg_temp.id('role_g')));
  PERFORM pg_temp.ok('moving its end date gave ' || v, v = 'RT412');
  v := pg_temp.run(format('DELETE FROM public.crew_positions WHERE id = %L', pg_temp.id('pos_g')));
  PERFORM pg_temp.ok('deleting its position gave ' || v, v = 'RT412');
  PERFORM pg_temp.as_admin();
  PERFORM pg_temp.ok('the role, its position or what''s kept is gone',
    pg_temp.has('crew_assignments', 'role_g') AND pg_temp.has('crew_positions', 'pos_g') AND pg_temp.kept('role_g'));
END $b$);

SELECT pg_temp.expect('a position with a kept role can''t be deleted', $b$
DECLARE v TEXT;
BEGIN
  PERFORM pg_temp.as_user('m');
  v := pg_temp.run(format('DELETE FROM public.crew_positions WHERE id = %L', pg_temp.id('pos_g')));
  PERFORM pg_temp.ok('deleting it gave ' || v, v = 'RT412');
  PERFORM pg_temp.as_admin();
  PERFORM pg_temp.ok('the position or what''s kept is gone',
    pg_temp.has('crew_positions', 'pos_g') AND pg_temp.kept('role_g'));
END $b$);

SELECT pg_temp.expect('a position without kept roles can be deleted', $b$
DECLARE v TEXT;
BEGIN
  PERFORM pg_temp.as_user('m');
  v := pg_temp.run(format('DELETE FROM public.crew_positions WHERE id = %L', pg_temp.id('pos_free')));
  PERFORM pg_temp.ok('deleting it gave ' || v, v = '1');
END $b$);

SELECT pg_temp.expect('a vessel or position can''t move to another organisation', $b$
DECLARE v TEXT;
BEGIN
  PERFORM pg_temp.as_user('m');
  v := pg_temp.run(format('UPDATE public.vessels SET org_id = %L WHERE id = %L', pg_temp.id('org2'), pg_temp.id('v')));
  PERFORM pg_temp.ok('moving the vessel gave ' || v, v = '42501');
  v := pg_temp.run(format('UPDATE public.crew_positions SET vessel_id = %L WHERE id = %L', pg_temp.id('v2'), pg_temp.id('pos_g')));
  PERFORM pg_temp.ok('moving a position with a kept role gave ' || v, v = '42501');
  v := pg_temp.run(format('UPDATE public.crew_positions SET vessel_id = %L WHERE id = %L', pg_temp.id('v2'), pg_temp.id('pos_free')));
  PERFORM pg_temp.ok('moving another position gave ' || v, v = '42501');
  v := pg_temp.run(format('UPDATE public.vessels SET name = ''X08 Renamed'' WHERE id = %L', pg_temp.id('v')));
  PERFORM pg_temp.ok('renaming the vessel gave ' || v, v = '1');
  v := pg_temp.run(format('UPDATE public.crew_positions SET title = ''X08 Renamed'' WHERE id = %L', pg_temp.id('pos_g')));
  PERFORM pg_temp.ok('renaming the position gave ' || v, v = '1');
  PERFORM pg_temp.as_admin();
  PERFORM pg_temp.ok('the vessel moved', (SELECT org_id FROM vessels WHERE id = pg_temp.id('v')) = pg_temp.id('org'));
  PERFORM pg_temp.ok('the kept rotation isn''t shown', pg_temp.shown('rot_g'));
END $b$);

SELECT pg_temp.expect('deleting the person''s account removes what''s kept', $b$
BEGIN
  DELETE FROM auth.users WHERE id = pg_temp.id('g');
  PERFORM pg_temp.ok('their role or what''s kept is still there',
    NOT pg_temp.has('crew_assignments', 'role_g') AND NOT pg_temp.kept('role_g'));
END $b$);

SELECT pg_temp.expect('a manager deleting their organisation removes what''s kept', $b$
DECLARE v TEXT;
BEGIN
  PERFORM pg_temp.as_user('m');
  v := pg_temp.run(format('DELETE FROM public.organizations WHERE id = %L', pg_temp.id('org3')));
  PERFORM pg_temp.ok('deleting the organisation gave ' || v, v = '1');
  PERFORM pg_temp.as_admin();
  PERFORM pg_temp.ok('its role or what''s kept is still there',
    NOT pg_temp.has('crew_assignments', 'role_t') AND NOT pg_temp.kept('role_t'));
END $b$);

SELECT pg_temp.expect('the guards can''t be called directly', $b$
BEGIN
  PERFORM pg_temp.ok('a guard can be run by an app role', NOT EXISTS (
    SELECT 1 FROM unnest(ARRAY['anon', 'authenticated', 'service_role']) r,
                  unnest(ARRAY['public.guard_role_changes()', 'public.keep_vessel_and_position_owner()']) f
     WHERE has_function_privilege(r, f, 'EXECUTE')));
  PERFORM pg_temp.ok('has_kept_history isn''t for signed-in users only',
    has_function_privilege('authenticated', 'public.has_kept_history(uuid, uuid)', 'EXECUTE')
    AND NOT has_function_privilege('anon', 'public.has_kept_history(uuid, uuid)', 'EXECUTE'));
  PERFORM pg_temp.as_user('k');
  PERFORM pg_temp.ok('someone who isn''t a manager learned a role is kept',
    NOT public.has_kept_history(pg_temp.id('role_g'), pg_temp.id('pos_g')));
  PERFORM pg_temp.as_admin();
END $b$);

DO $$
BEGIN
  IF EXISTS (SELECT 1 FROM x08_failed) THEN
    RAISE EXCEPTION 'X-08 FIXTURE FAILED:%', (SELECT string_agg(E'\n  - ' || label || ': ' || detail, '' ORDER BY ord) FROM x08_failed);
  END IF;
END $$;
ROLLBACK;
SELECT 'X08_OK';
SQL

# ---------------------------------------------------------------------------
# X-09 Fixture: one vessel per organisation (033)
#
# A unique index allows one vessel per organisation, and nobody deletes a vessel through
# the API. A new organisation can still set up its vessel.
# ---------------------------------------------------------------------------
echo "==> Running X-09 fixture (one vessel per organisation)..."

run_fixture "X-09" X09_OK "one vessel per organisation" <<'SQL'
BEGIN;
CREATE TEMP TABLE x09_failed (ord SERIAL, label TEXT, detail TEXT);

CREATE FUNCTION pg_temp.id(p TEXT) RETURNS UUID LANGUAGE sql IMMUTABLE AS
$$ SELECT md5('x09-' || p)::uuid $$;

CREATE FUNCTION pg_temp.as_user(p TEXT) RETURNS VOID LANGUAGE plpgsql AS $$
BEGIN
  PERFORM set_config('request.jwt.claims', json_build_object('sub', pg_temp.id(p))::text, true);
  PERFORM set_config('role', 'authenticated', true);
END $$;

CREATE FUNCTION pg_temp.as_admin() RETURNS VOID LANGUAGE plpgsql AS $$
BEGIN
  PERFORM set_config('role', 'postgres', true);
END $$;

CREATE FUNCTION pg_temp.ok(p_label TEXT, p_pass BOOLEAN) RETURNS VOID LANGUAGE plpgsql AS $$
BEGIN
  IF p_pass IS NOT TRUE THEN RAISE EXCEPTION '%', p_label; END IF;
END $$;

CREATE FUNCTION pg_temp.run(p_sql TEXT) RETURNS TEXT LANGUAGE plpgsql AS $$
DECLARE v_rows INT;
BEGIN
  EXECUTE p_sql;
  GET DIAGNOSTICS v_rows = ROW_COUNT;
  RETURN v_rows::text;
EXCEPTION WHEN OTHERS THEN
  RETURN SQLSTATE;
END $$;

CREATE FUNCTION pg_temp.vessels(p_org TEXT) RETURNS INT LANGUAGE sql AS
$$ SELECT count(*)::int FROM public.vessels WHERE org_id = pg_temp.id(p_org) $$;

CREATE FUNCTION pg_temp.expect(p_label TEXT, p_body TEXT) RETURNS VOID LANGUAGE plpgsql AS $$
BEGIN
  BEGIN
    EXECUTE 'DO $case$ ' || p_body || ' $case$';
    RAISE EXCEPTION 'undo the case' USING ERRCODE = 'X09OK';
  EXCEPTION WHEN OTHERS THEN
    IF SQLSTATE <> 'X09OK' THEN
      INSERT INTO x09_failed (label, detail) VALUES (p_label, SQLSTATE || ' ' || SQLERRM);
    END IF;
  END;
END $$;

-- m manages an organisation with a vessel. n has just signed up.
DO $$
BEGIN
  INSERT INTO auth.users (id, email, encrypted_password, email_confirmed_at, created_at, updated_at, raw_app_meta_data, raw_user_meta_data, aud, role)
  SELECT pg_temp.id(n), 'x09-' || n || '-test@example.com', 'x', now(), now(), now(), '{}', '{}', 'authenticated', 'authenticated'
  FROM unnest(ARRAY['m', 'n']) n;
  INSERT INTO organizations (id, name, created_by) VALUES (pg_temp.id('org'), 'X09 Org', pg_temp.id('m'));
  INSERT INTO org_memberships (org_id, user_id, role, accepted_at)
  VALUES (pg_temp.id('org'), pg_temp.id('m'), 'manager', now() - interval '400 days');
  INSERT INTO vessels (id, org_id, name) VALUES (pg_temp.id('v'), pg_temp.id('org'), 'X09 Vessel');
END $$;

SELECT pg_temp.expect('an organisation can''t have a second vessel', $b$
DECLARE v TEXT;
BEGIN
  PERFORM pg_temp.as_user('m');
  v := pg_temp.run(format('INSERT INTO public.vessels (org_id, name) VALUES (%L, ''X09 Second'')', pg_temp.id('org')));
  PERFORM pg_temp.ok('adding a second vessel gave ' || v, v = '23505');
  PERFORM pg_temp.as_admin();
  PERFORM pg_temp.ok('the organisation doesn''t have one vessel', pg_temp.vessels('org') = 1);
END $b$);

SELECT pg_temp.expect('a manager can''t delete the vessel', $b$
DECLARE v TEXT;
BEGIN
  PERFORM pg_temp.as_user('m');
  v := pg_temp.run(format('DELETE FROM public.vessels WHERE id = %L', pg_temp.id('v')));
  PERFORM pg_temp.ok('deleting the vessel gave ' || v, v = '0');
  PERFORM pg_temp.as_admin();
  PERFORM pg_temp.ok('the vessel is gone', pg_temp.vessels('org') = 1);
END $b$);

SELECT pg_temp.expect('a new organisation can set up its vessel', $b$
BEGIN
  PERFORM pg_temp.as_user('n');
  INSERT INTO organizations (id, name, created_by) VALUES (pg_temp.id('org_n'), 'X09 New Org', pg_temp.id('n'));
  INSERT INTO org_memberships (org_id, user_id, role, accepted_at) VALUES (pg_temp.id('org_n'), pg_temp.id('n'), 'manager', now());
  INSERT INTO vessels (org_id, name) VALUES (pg_temp.id('org_n'), 'X09 New Vessel');
  PERFORM pg_temp.as_admin();
  PERFORM pg_temp.ok('the new organisation doesn''t have its vessel', pg_temp.vessels('org_n') = 1);
END $b$);

SELECT pg_temp.expect('the database allows one vessel per organisation', $b$
BEGIN
  PERFORM pg_temp.ok('there''s no unique index on vessels(org_id) alone', EXISTS (
    SELECT 1 FROM pg_index i
     WHERE i.indrelid = 'public.vessels'::regclass AND i.indisunique AND i.indpred IS NULL
       AND i.indnatts = 1 AND i.indkey[0] = (
         SELECT attnum FROM pg_attribute WHERE attrelid = 'public.vessels'::regclass AND attname = 'org_id')));
END $b$);

DO $$
BEGIN
  IF EXISTS (SELECT 1 FROM x09_failed) THEN
    RAISE EXCEPTION 'X-09 FIXTURE FAILED:%', (SELECT string_agg(E'\n  - ' || label || ': ' || detail, '' ORDER BY ord) FROM x09_failed);
  END IF;
END $$;
ROLLBACK;
SELECT 'X09_OK';
SQL

# ---------------------------------------------------------------------------
# X-10 Fixture: Reassign ends the old role and adds the new one in one step (033)
#
# manager_reassign_role ends every open role the person has in the organisation the day
# before the new start (or replaces one that wouldn't have started by then), then adds the
# new role. Rotations aren't touched. RT409 means the role has changed, isn't the
# caller's to change, or they already hold that position; 42501 means the new position
# is in another organisation. Signed-in users can call it; anon and the service role can't.
# ---------------------------------------------------------------------------
echo "==> Running X-10 fixture (Reassign in one step)..."

run_fixture "X-10" X10_OK "Reassign ends the old role and adds the new one in one step" <<'SQL'
BEGIN;
CREATE TEMP TABLE x10_failed (ord SERIAL, label TEXT, detail TEXT);

CREATE FUNCTION pg_temp.id(p TEXT) RETURNS UUID LANGUAGE sql IMMUTABLE AS
$$ SELECT md5('x10-' || p)::uuid $$;

CREATE FUNCTION pg_temp.as_user(p TEXT) RETURNS VOID LANGUAGE plpgsql AS $$
BEGIN
  PERFORM set_config('request.jwt.claims', json_build_object('sub', pg_temp.id(p))::text, true);
  PERFORM set_config('role', 'authenticated', true);
END $$;

CREATE FUNCTION pg_temp.as_admin() RETURNS VOID LANGUAGE plpgsql AS $$
BEGIN
  PERFORM set_config('role', 'postgres', true);
END $$;

CREATE FUNCTION pg_temp.ok(p_label TEXT, p_pass BOOLEAN) RETURNS VOID LANGUAGE plpgsql AS $$
BEGIN
  IF p_pass IS NOT TRUE THEN RAISE EXCEPTION '%', p_label; END IF;
END $$;

-- Reassign as the current user: the new role's id, or the SQLSTATE it raised
CREATE FUNCTION pg_temp.reassign(p_role UUID, p_position UUID, p_start DATE) RETURNS TEXT LANGUAGE plpgsql AS $$
BEGIN
  RETURN public.manager_reassign_role(p_role, p_position, p_start)::text;
EXCEPTION WHEN OTHERS THEN
  RETURN SQLSTATE;
END $$;

-- A person's roles and rotations, read as the database owner
CREATE FUNCTION pg_temp.roles(p_user TEXT) RETURNS JSONB LANGUAGE sql AS $$
  SELECT jsonb_agg(jsonb_build_object('id', id, 'position', position_id, 'start', start_date, 'end', end_date)
                   ORDER BY start_date, id)
    FROM public.crew_assignments WHERE user_id = pg_temp.id(p_user)
$$;

CREATE FUNCTION pg_temp.open_roles(p_user TEXT) RETURNS UUID[] LANGUAGE sql AS $$
  SELECT array_agg(id ORDER BY id) FROM public.crew_assignments
   WHERE user_id = pg_temp.id(p_user) AND end_date IS NULL
$$;

CREATE FUNCTION pg_temp.rotations(p_user TEXT) RETURNS JSONB LANGUAGE sql AS $$
  SELECT jsonb_agg(to_jsonb(r) ORDER BY id) FROM public.rotations r WHERE user_id = pg_temp.id(p_user)
$$;

-- The partner position that saves check against, as m sees it
CREATE FUNCTION pg_temp.pair(p_user TEXT) RETURNS UUID LANGUAGE plpgsql AS $$
BEGIN
  PERFORM set_config('request.jwt.claims', json_build_object('sub', pg_temp.id('m'))::text, true);
  RETURN public.managed_rotation_pair(pg_temp.id(p_user));
END $$;

CREATE FUNCTION pg_temp.expect(p_label TEXT, p_body TEXT) RETURNS VOID LANGUAGE plpgsql AS $$
BEGIN
  BEGIN
    EXECUTE 'DO $case$ ' || p_body || ' $case$';
    RAISE EXCEPTION 'undo the case' USING ERRCODE = 'X10OK';
  EXCEPTION WHEN OTHERS THEN
    IF SQLSTATE <> 'X10OK' THEN
      INSERT INTO x10_failed (label, detail) VALUES (p_label, SQLSTATE || ' ' || SQLERRM);
    END IF;
  END;
END $$;

-- m manages org and is aboard. m2 manages org2, and m3 manages both. h, h2 and cr
-- accepted in org; h also in org2. pn is pending. Positions pN pair with qN. h2 has two
-- open roles, as older app versions could leave.
DO $$
BEGIN
  INSERT INTO auth.users (id, email, encrypted_password, email_confirmed_at, created_at, updated_at, raw_app_meta_data, raw_user_meta_data, aud, role)
  SELECT pg_temp.id(n), 'x10-' || n || '-test@example.com', 'x', now(), now(), now(), '{}', '{}', 'authenticated', 'authenticated'
  FROM unnest(ARRAY['m', 'm2', 'm3', 'h', 'h2', 'cr', 'pn']) n;
  INSERT INTO organizations (id, name, created_by) VALUES
    (pg_temp.id('org'), 'X10 Org', pg_temp.id('m')),
    (pg_temp.id('org2'), 'X10 Org Two', pg_temp.id('m2'));
  INSERT INTO org_memberships (org_id, user_id, role, accepted_at) VALUES
    (pg_temp.id('org'), pg_temp.id('m'), 'manager', now() - interval '400 days'),
    (pg_temp.id('org'), pg_temp.id('m3'), 'manager', now() - interval '400 days'),
    (pg_temp.id('org'), pg_temp.id('h'), 'crew', now() - interval '60 days'),
    (pg_temp.id('org'), pg_temp.id('h2'), 'crew', now() - interval '60 days'),
    (pg_temp.id('org'), pg_temp.id('cr'), 'crew', now() - interval '60 days'),
    (pg_temp.id('org'), pg_temp.id('pn'), 'crew', NULL),
    (pg_temp.id('org2'), pg_temp.id('m2'), 'manager', now() - interval '400 days'),
    (pg_temp.id('org2'), pg_temp.id('m3'), 'manager', now() - interval '400 days'),
    (pg_temp.id('org2'), pg_temp.id('h'), 'crew', now() - interval '60 days');
  INSERT INTO vessels (id, org_id, name) VALUES
    (pg_temp.id('v'), pg_temp.id('org'), 'X10 Vessel'),
    (pg_temp.id('v2'), pg_temp.id('org2'), 'X10 Vessel Two');
  INSERT INTO crew_positions (id, vessel_id, title)
  SELECT pg_temp.id(n), pg_temp.id('v'), 'X10 ' || n FROM unnest(ARRAY['p1', 'p2', 'p3', 'q1', 'q2', 'q3']) n;
  INSERT INTO crew_positions (id, vessel_id, title) VALUES (pg_temp.id('x1'), pg_temp.id('v2'), 'X10 Other');
  UPDATE crew_positions SET rotation_pair_id = pg_temp.id('q' || right(title, 1)) WHERE title IN ('X10 p1', 'X10 p2', 'X10 p3');
  UPDATE crew_positions SET rotation_pair_id = pg_temp.id('p' || right(title, 1)) WHERE title IN ('X10 q1', 'X10 q2', 'X10 q3');
  INSERT INTO crew_assignments (id, position_id, user_id, start_date) VALUES
    (pg_temp.id('role_h'), pg_temp.id('p1'), pg_temp.id('h'), CURRENT_DATE - 40),
    (pg_temp.id('role_h2a'), pg_temp.id('p1'), pg_temp.id('h2'), CURRENT_DATE - 40),
    (pg_temp.id('role_h2b'), pg_temp.id('p2'), pg_temp.id('h2'), CURRENT_DATE - 10),
    (pg_temp.id('role_cr'), pg_temp.id('q1'), pg_temp.id('cr'), CURRENT_DATE - 30),
    (pg_temp.id('role_m'), pg_temp.id('q2'), pg_temp.id('m'), CURRENT_DATE - 30),
    (pg_temp.id('role_pn'), pg_temp.id('p3'), pg_temp.id('pn'), CURRENT_DATE - 5);

  -- A day m scheduled for h that needs acknowledging
  PERFORM pg_temp.as_user('m');
  PERFORM public.manager_upsert_rotation(p_user_id => pg_temp.id('h'), p_start_date => CURRENT_DATE + 5,
    p_end_date => CURRENT_DATE + 10, p_rotation_type => 'onboard', p_crew_member => 'crew_a', p_requires_ack => true);
  PERFORM pg_temp.as_admin();
END $$;

SELECT pg_temp.expect('Reassign ends the old role the day before and adds the new one', $b$
DECLARE v_rotations JSONB := pg_temp.rotations('h'); v_new TEXT; v TEXT;
BEGIN
  PERFORM pg_temp.as_user('m');
  v_new := pg_temp.reassign(pg_temp.id('role_h'), pg_temp.id('p2'), CURRENT_DATE);
  PERFORM pg_temp.ok('Reassign gave ' || v_new, length(v_new) = 36);
  PERFORM pg_temp.ok('the manager lost access', public.is_manager_of_user(pg_temp.id('h')));
  v := pg_temp.reassign(pg_temp.id('role_h'), pg_temp.id('p2'), CURRENT_DATE);
  PERFORM pg_temp.ok('the same Reassign again gave ' || v, v = 'RT409');
  v := pg_temp.reassign(pg_temp.id('role_h'), pg_temp.id('p3'), CURRENT_DATE);
  PERFORM pg_temp.ok('reassigning the ended role to another position gave ' || v, v = 'RT409');
  PERFORM pg_temp.as_admin();
  PERFORM pg_temp.ok('the old role didn''t end the day before',
    (SELECT end_date FROM crew_assignments WHERE id = pg_temp.id('role_h')) = CURRENT_DATE - 1);
  PERFORM pg_temp.ok('the new role isn''t their only open role', pg_temp.open_roles('h') = ARRAY[v_new::uuid]);
  PERFORM pg_temp.ok('the new role isn''t in the new position from the new start',
    (SELECT position_id = pg_temp.id('p2') AND start_date = CURRENT_DATE FROM crew_assignments WHERE id = v_new::uuid));
  PERFORM pg_temp.ok('their rotations changed', pg_temp.rotations('h') = v_rotations);
END $b$);

SELECT pg_temp.expect('Reassign from on or before the old start replaces the old role', $b$
DECLARE v_new TEXT; v TEXT;
BEGIN
  PERFORM pg_temp.as_user('m');
  v_new := pg_temp.reassign(pg_temp.id('role_h'), pg_temp.id('p2'), CURRENT_DATE - 40);
  PERFORM pg_temp.ok('Reassign gave ' || v_new, length(v_new) = 36);
  v := pg_temp.reassign(pg_temp.id('role_h'), pg_temp.id('p2'), CURRENT_DATE - 40);
  PERFORM pg_temp.ok('the same Reassign again gave ' || v, v = 'RT409');
  PERFORM pg_temp.as_admin();
  PERFORM pg_temp.ok('the old role is still there', NOT EXISTS (SELECT 1 FROM crew_assignments WHERE id = pg_temp.id('role_h')));
  PERFORM pg_temp.ok('the new role isn''t their only role',
    pg_temp.roles('h') = jsonb_build_array(jsonb_build_object('id', v_new::uuid, 'position', pg_temp.id('p2'),
                                                              'start', CURRENT_DATE - 40, 'end', NULL)));
END $b$);

SELECT pg_temp.expect('Reassign to a position they already hold changes nothing', $b$
DECLARE v_roles JSONB; v TEXT;
BEGIN
  INSERT INTO crew_assignments (id, position_id, user_id, start_date)
  VALUES (pg_temp.id('role_h_p2'), pg_temp.id('p2'), pg_temp.id('h'), CURRENT_DATE - 10);
  v_roles := pg_temp.roles('h');
  PERFORM pg_temp.as_user('m');
  v := pg_temp.reassign(pg_temp.id('role_h'), pg_temp.id('p2'), CURRENT_DATE);
  PERFORM pg_temp.ok('Reassign to a position they hold gave ' || v, v = 'RT409');
  v := pg_temp.reassign(pg_temp.id('role_h'), pg_temp.id('p1'), CURRENT_DATE);
  PERFORM pg_temp.ok('Reassign to the same position gave ' || v, v = 'RT409');
  PERFORM pg_temp.as_admin();
  PERFORM pg_temp.ok('their roles changed', pg_temp.roles('h') = v_roles);
END $b$);

SELECT pg_temp.expect('Reassign ends every open role, so partner checks follow the new one', $b$
DECLARE v_new TEXT;
BEGIN
  PERFORM pg_temp.ok('the partner position wasn''t the oldest role''s to start with', pg_temp.pair('h2') = pg_temp.id('q1'));
  PERFORM pg_temp.as_user('m');
  v_new := pg_temp.reassign(pg_temp.id('role_h2b'), pg_temp.id('p3'), CURRENT_DATE);
  PERFORM pg_temp.ok('Reassign gave ' || v_new, length(v_new) = 36);
  PERFORM pg_temp.as_admin();
  PERFORM pg_temp.ok('both old roles didn''t end the day before',
    (SELECT count(*) = 2 AND bool_and(end_date = CURRENT_DATE - 1) FROM crew_assignments
      WHERE id IN (pg_temp.id('role_h2a'), pg_temp.id('role_h2b'))));
  PERFORM pg_temp.ok('the new role isn''t their only open role', pg_temp.open_roles('h2') = ARRAY[v_new::uuid]);
  PERFORM pg_temp.ok('the partner position isn''t the new role''s', pg_temp.pair('h2') = pg_temp.id('q3'));
END $b$);

SELECT pg_temp.expect('only the role''s managers can reassign it, within their organisation', $b$
DECLARE v_roles JSONB := pg_temp.roles('h'); v TEXT;
BEGIN
  PERFORM pg_temp.as_user('m2');
  v := pg_temp.reassign(pg_temp.id('role_h'), pg_temp.id('x1'), CURRENT_DATE);
  PERFORM pg_temp.ok('another organisation''s manager got ' || v, v = 'RT409');
  PERFORM pg_temp.as_user('cr');
  v := pg_temp.reassign(pg_temp.id('role_h'), pg_temp.id('p2'), CURRENT_DATE);
  PERFORM pg_temp.ok('crew got ' || v, v = 'RT409');
  PERFORM pg_temp.as_user('m');
  v := pg_temp.reassign(gen_random_uuid(), pg_temp.id('p2'), CURRENT_DATE);
  PERFORM pg_temp.ok('a made-up role got ' || v, v = 'RT409');
  v := pg_temp.reassign(pg_temp.id('role_h'), pg_temp.id('x1'), CURRENT_DATE);
  PERFORM pg_temp.ok('a position in an organisation they don''t manage got ' || v, v = '42501');
  v := pg_temp.reassign(pg_temp.id('role_h'), NULL, CURRENT_DATE);
  PERFORM pg_temp.ok('no position got ' || v, v = '22004');
  PERFORM pg_temp.as_user('m3');
  v := pg_temp.reassign(pg_temp.id('role_h'), pg_temp.id('x1'), CURRENT_DATE);
  PERFORM pg_temp.ok('a position in their other organisation got ' || v, v = '42501');
  PERFORM pg_temp.as_admin();
  PERFORM pg_temp.ok('their roles changed', pg_temp.roles('h') = v_roles);
  PERFORM pg_temp.ok('signed-in users can''t run Reassign, or anon or the service role can',
    has_function_privilege('authenticated', 'public.manager_reassign_role(uuid, uuid, date)', 'EXECUTE')
    AND NOT has_function_privilege('anon', 'public.manager_reassign_role(uuid, uuid, date)', 'EXECUTE')
    AND NOT has_function_privilege('service_role', 'public.manager_reassign_role(uuid, uuid, date)', 'EXECUTE'));
END $b$);

SELECT pg_temp.expect('a future Reassign keeps the old role until the day before', $b$
DECLARE v_new TEXT;
BEGIN
  PERFORM pg_temp.as_user('m');
  v_new := pg_temp.reassign(pg_temp.id('role_h'), pg_temp.id('p2'), CURRENT_DATE + 10);
  PERFORM pg_temp.ok('Reassign gave ' || v_new, length(v_new) = 36);
  PERFORM pg_temp.as_admin();
  PERFORM pg_temp.ok('the old role doesn''t end the day before',
    (SELECT end_date FROM crew_assignments WHERE id = pg_temp.id('role_h')) = CURRENT_DATE + 9);
  PERFORM pg_temp.ok('the new role doesn''t start then',
    (SELECT start_date FROM crew_assignments WHERE id = v_new::uuid) = CURRENT_DATE + 10);
  PERFORM pg_temp.ok('the partner position isn''t still the old role''s', pg_temp.pair('h') = pg_temp.id('q1'));
END $b$);

SELECT pg_temp.expect('managers can reassign themselves, and pending people can be reassigned', $b$
DECLARE v TEXT;
BEGIN
  PERFORM pg_temp.as_user('m');
  v := pg_temp.reassign(pg_temp.id('role_m'), pg_temp.id('q3'), CURRENT_DATE);
  PERFORM pg_temp.ok('reassigning themselves gave ' || v, length(v) = 36);
  v := pg_temp.reassign(pg_temp.id('role_pn'), pg_temp.id('p2'), CURRENT_DATE);
  PERFORM pg_temp.ok('reassigning someone pending gave ' || v, length(v) = 36);
  PERFORM pg_temp.as_admin();
  PERFORM pg_temp.ok('the pending person''s old role didn''t end the day before',
    (SELECT end_date FROM crew_assignments WHERE id = pg_temp.id('role_pn')) = CURRENT_DATE - 1);
END $b$);

DO $$
BEGIN
  IF EXISTS (SELECT 1 FROM x10_failed) THEN
    RAISE EXCEPTION 'X-10 FIXTURE FAILED:%', (SELECT string_agg(E'\n  - ' || label || ': ' || detail, '' ORDER BY ord) FROM x10_failed);
  END IF;
END $$;
ROLLBACK;
SELECT 'X10_OK';
SQL

# ---------------------------------------------------------------------------
# X-11 Fixture: the crew member's manager access switch (034)
#
# org_memberships.manager_access_paused_at, changed only through set_manager_access. While
# it's off, managers of that organisation read nothing of the person directly and can
# change nothing. The vessel schedule shows the past up to the day before the pause (UTC),
# as written before that day, plus the days the managers scheduled or locked. Those days
# stay the manager's on the crew side, and still count for the pair check.
# ---------------------------------------------------------------------------
echo "==> Running X-11 fixture (the manager access switch)..."

run_fixture "X-11" X11_OK "while manager access is off, managers see only the past and their own days" <<'SQL'
BEGIN;
CREATE TEMP TABLE x11_failed (ord SERIAL, label TEXT, detail TEXT);

CREATE FUNCTION pg_temp.id(p TEXT) RETURNS UUID LANGUAGE sql IMMUTABLE AS
$$ SELECT md5('x11-' || p)::uuid $$;

CREATE FUNCTION pg_temp.as_user(p TEXT) RETURNS VOID LANGUAGE plpgsql AS $$
BEGIN
  PERFORM set_config('request.jwt.claims', json_build_object('sub', pg_temp.id(p))::text, true);
  PERFORM set_config('role', 'authenticated', true);
END $$;

CREATE FUNCTION pg_temp.as_admin() RETURNS VOID LANGUAGE plpgsql AS $$
BEGIN
  PERFORM set_config('role', 'postgres', true);
END $$;

CREATE FUNCTION pg_temp.ok(p_label TEXT, p_pass BOOLEAN) RETURNS VOID LANGUAGE plpgsql AS $$
BEGIN
  IF p_pass IS NOT TRUE THEN RAISE EXCEPTION '%', p_label; END IF;
END $$;

-- Runs a statement as the current user: 'ok', or the SQLSTATE and message it raised
CREATE FUNCTION pg_temp.try(p_sql TEXT) RETURNS TEXT LANGUAGE plpgsql AS $$
BEGIN
  EXECUTE p_sql;
  RETURN 'ok';
EXCEPTION WHEN OTHERS THEN
  RETURN SQLSTATE || ' ' || SQLERRM;
END $$;

-- c's switch in org, as c: the time it returned
CREATE FUNCTION pg_temp.switch(p_on BOOLEAN) RETURNS TIMESTAMPTZ LANGUAGE plpgsql AS $$
DECLARE v TIMESTAMPTZ;
BEGIN
  PERFORM pg_temp.as_user('c');
  v := public.set_manager_access(pg_temp.id('org'), p_on);
  PERFORM pg_temp.as_admin();
  RETURN v;
END $$;

-- The day before the pause, as the database works it out
CREATE FUNCTION pg_temp.cut() RETURNS DATE LANGUAGE sql AS $$
  SELECT (manager_access_paused_at AT TIME ZONE 'UTC')::date - 1 FROM public.org_memberships
   WHERE org_id = pg_temp.id('org') AND user_id = pg_temp.id('c')
$$;

-- c's rows in the vessel schedule, as m sees them: rotation key -> its end date
CREATE FUNCTION pg_temp.schedule() RETURNS JSONB LANGUAGE plpgsql AS $$
DECLARE v JSONB;
BEGIN
  PERFORM pg_temp.as_user('m');
  SELECT COALESCE(jsonb_object_agg(k.k, g.end_date), '{}') INTO v
    FROM public.get_vessel_rotations(pg_temp.id('v'), CURRENT_DATE - 100, CURRENT_DATE + 100) g
    LEFT JOIN unnest(ARRAY['r_past', 'r_old', 'r_held', 'r_lockd', 'r_onb', 'r_proj', 'r_today', 'r_new_held', 'r_while']) k(k)
      ON pg_temp.id(k.k) = g.rotation_id
   WHERE g.user_id = pg_temp.id('c');
  PERFORM pg_temp.as_admin();
  RETURN v;
END $$;

-- What m can read of c directly
CREATE FUNCTION pg_temp.reads() RETURNS JSONB LANGUAGE plpgsql AS $$
DECLARE v JSONB;
BEGIN
  PERFORM pg_temp.as_user('m');
  v := jsonb_build_object(
    'manager', public.is_manager_of_user(pg_temp.id('c')),
    'rotations', (SELECT count(*) FROM rotations WHERE user_id = pg_temp.id('c')),
    'audit', (SELECT count(*) FROM rotation_audit WHERE user_id = pg_temp.id('c')),
    'acks', (SELECT count(*) FROM rotation_acks WHERE user_id = pg_temp.id('c')),
    'dates', (SELECT count(*) FROM important_dates WHERE user_id = pg_temp.id('c')),
    'share', (SELECT count(*) FROM share_links WHERE user_id = pg_temp.id('c')));
  PERFORM pg_temp.as_admin();
  RETURN v;
END $$;

CREATE FUNCTION pg_temp.rot(p_key TEXT) RETURNS JSONB LANGUAGE sql AS $$
  SELECT to_jsonb(r) FROM public.rotations r WHERE r.id = pg_temp.id(p_key)
$$;

CREATE FUNCTION pg_temp.expect(p_label TEXT, p_body TEXT) RETURNS VOID LANGUAGE plpgsql AS $$
BEGIN
  BEGIN
    EXECUTE 'DO $case$ ' || p_body || ' $case$';
    RAISE EXCEPTION 'undo the case' USING ERRCODE = 'X11OK';
  EXCEPTION WHEN OTHERS THEN
    IF SQLSTATE <> 'X11OK' THEN
      INSERT INTO x11_failed (label, detail) VALUES (p_label, SQLSTATE || ' ' || SQLERRM);
    END IF;
  END;
END $$;

-- m manages org; c and d are accepted crew in paired positions p1 and q1; e is pending.
-- c's rows, all written 20 days ago: r_past and r_held (m scheduled them), r_lockd (crew
-- made, m locked it), r_old (crew made, runs past today), r_onb (crew made, onboard, later)
-- and r_proj (a projection).
DO $$
BEGIN
  INSERT INTO auth.users (id, email, encrypted_password, email_confirmed_at, created_at, updated_at, raw_app_meta_data, raw_user_meta_data, aud, role)
  SELECT pg_temp.id(n), 'x11-' || n || '-test@example.com', 'x', now(), now(), now(), '{}', '{}', 'authenticated', 'authenticated'
  FROM unnest(ARRAY['m', 'c', 'd', 'e']) n;
  INSERT INTO organizations (id, name, created_by) VALUES (pg_temp.id('org'), 'X11 Org', pg_temp.id('m'));
  INSERT INTO org_memberships (org_id, user_id, role, accepted_at) VALUES
    (pg_temp.id('org'), pg_temp.id('m'), 'manager', now() - interval '400 days'),
    (pg_temp.id('org'), pg_temp.id('c'), 'crew', now() - interval '60 days'),
    (pg_temp.id('org'), pg_temp.id('d'), 'crew', now() - interval '60 days'),
    (pg_temp.id('org'), pg_temp.id('e'), 'crew', NULL);
  INSERT INTO vessels (id, org_id, name) VALUES (pg_temp.id('v'), pg_temp.id('org'), 'X11 Vessel');
  INSERT INTO crew_positions (id, vessel_id, title, rotation_pair_id) VALUES
    (pg_temp.id('p1'), pg_temp.id('v'), 'X11 p1', NULL),
    (pg_temp.id('q1'), pg_temp.id('v'), 'X11 q1', NULL);
  UPDATE crew_positions SET rotation_pair_id = pg_temp.id('q1') WHERE id = pg_temp.id('p1');
  UPDATE crew_positions SET rotation_pair_id = pg_temp.id('p1') WHERE id = pg_temp.id('q1');
  INSERT INTO crew_assignments (id, position_id, user_id, start_date) VALUES
    (pg_temp.id('role_c'), pg_temp.id('p1'), pg_temp.id('c'), CURRENT_DATE - 50),
    (pg_temp.id('role_d'), pg_temp.id('q1'), pg_temp.id('d'), CURRENT_DATE - 50),
    (pg_temp.id('role_e'), pg_temp.id('p1'), pg_temp.id('e'), CURRENT_DATE - 50);

  -- Written as m, so the audit log has an actor
  PERFORM pg_temp.as_user('m');
  PERFORM pg_temp.as_admin();
  INSERT INTO rotations (id, user_id, start_date, end_date, rotation_type, crew_member, is_projected, created_via, locked) VALUES
    (pg_temp.id('r_past'), pg_temp.id('c'), CURRENT_DATE - 30, CURRENT_DATE - 5, 'onboard', 'crew_a', false, 'manager', false),
    (pg_temp.id('r_old'), pg_temp.id('c'), CURRENT_DATE - 4, CURRENT_DATE + 10, 'off', 'crew_a', false, 'crew', false),
    (pg_temp.id('r_held'), pg_temp.id('c'), CURRENT_DATE + 11, CURRENT_DATE + 40, 'onboard', 'crew_a', false, 'manager', false),
    (pg_temp.id('r_lockd'), pg_temp.id('c'), CURRENT_DATE + 45, CURRENT_DATE + 48, 'onboard', 'crew_a', false, 'crew', true),
    (pg_temp.id('r_onb'), pg_temp.id('c'), CURRENT_DATE + 70, CURRENT_DATE + 75, 'onboard', 'crew_a', false, 'crew', false),
    (pg_temp.id('r_proj'), pg_temp.id('c'), CURRENT_DATE - 12, CURRENT_DATE - 10, 'off', 'crew_a', true, 'crew', false);
  INSERT INTO rotation_acks (rotation_id, user_id, delivered_at) VALUES (pg_temp.id('r_held'), pg_temp.id('c'), now());
  INSERT INTO important_dates (user_id, date, label) VALUES (pg_temp.id('c'), CURRENT_DATE + 3, 'X11 date');
  INSERT INTO share_links (user_id) VALUES (pg_temp.id('c'));
  UPDATE rotation_audit SET created_at = created_at - interval '20 days';
END $$;

SELECT pg_temp.expect('X-11a: while it''s on, managers read everything as before', $b$
DECLARE v JSONB := pg_temp.reads();
BEGIN
  PERFORM pg_temp.ok('m''s reads with access on: ' || v::text,
    v = jsonb_build_object('manager', true, 'rotations', 6, 'audit', 6, 'acks', 1, 'dates', 1, 'share', 1));
  PERFORM pg_temp.ok('accepted crew don''t start on',
    NOT EXISTS (SELECT 1 FROM org_memberships WHERE manager_access_paused_at IS NOT NULL));
END $b$);

SELECT pg_temp.expect('X-11a: while it''s off, managers read nothing of the person directly', $b$
DECLARE v JSONB; v_at TIMESTAMPTZ := pg_temp.switch(false);
BEGIN
  PERFORM pg_temp.ok('turning it off didn''t return the time', v_at = now());
  v := pg_temp.reads();
  PERFORM pg_temp.ok('m''s reads with access off: ' || v::text,
    v = jsonb_build_object('manager', false, 'rotations', 0, 'audit', 0, 'acks', 0, 'dates', 0, 'share', 0));
  PERFORM pg_temp.as_user('c');
  PERFORM pg_temp.ok('c can''t read their own rows', (SELECT count(*) FROM rotations WHERE user_id = pg_temp.id('c')) = 6);
  PERFORM pg_temp.as_admin();
  PERFORM pg_temp.ok('anon lost EXECUTE on is_manager_of_user (share links need it)',
    has_function_privilege('anon', 'public.is_manager_of_user(uuid)', 'EXECUTE'));
  PERFORM pg_temp.ok('the new functions aren''t for signed-in users only',
    has_function_privilege('authenticated', 'public.set_manager_access(uuid, boolean)', 'EXECUTE')
    AND has_function_privilege('authenticated', 'public.leave_organisation(uuid)', 'EXECUTE')
    AND NOT has_function_privilege('anon', 'public.set_manager_access(uuid, boolean)', 'EXECUTE')
    AND NOT has_function_privilege('anon', 'public.leave_organisation(uuid)', 'EXECUTE')
    AND NOT has_function_privilege('service_role', 'public.set_manager_access(uuid, boolean)', 'EXECUTE')
    AND NOT has_function_privilege('service_role', 'public.leave_organisation(uuid)', 'EXECUTE'));
END $b$);

SELECT pg_temp.expect('X-11b: while it''s off, every manager write is refused', $b$
DECLARE v TEXT; v_save JSONB; v_date UUID;
BEGIN
  PERFORM pg_temp.as_user('m');
  v_save := public.manager_apply_rotation_batch(jsonb_build_array(jsonb_build_object('user_id', pg_temp.id('c'),
    'start_date', CURRENT_DATE + 80, 'end_date', CURRENT_DATE + 82, 'rotation_type', 'off', 'crew_member', 'crew_a')));
  v_date := public.manager_add_important_date(p_user_id => pg_temp.id('c'), p_date => CURRENT_DATE + 4, p_label => 'X11 m date');
  PERFORM pg_temp.switch(false);
  PERFORM pg_temp.as_user('m');
  FOREACH v IN ARRAY ARRAY[
    format('SELECT public.manager_upsert_rotation(%L, CURRENT_DATE + 90, CURRENT_DATE + 91, ''off'', ''crew_a'')', pg_temp.id('c')),
    format('SELECT public.manager_upsert_rotation(%L, CURRENT_DATE + 11, CURRENT_DATE + 41, ''onboard'', ''crew_a'', %L)', pg_temp.id('c'), pg_temp.id('r_held')),
    format('SELECT public.manager_bulk_create_rotations(%L, %L::jsonb)', pg_temp.id('c'),
      jsonb_build_array(jsonb_build_object('start_date', CURRENT_DATE + 90, 'end_date', CURRENT_DATE + 91, 'rotation_type', 'off', 'crew_member', 'crew_a'))),
    format('SELECT public.manager_apply_rotation_batch(%L::jsonb)',
      jsonb_build_array(jsonb_build_object('user_id', pg_temp.id('c'), 'start_date', CURRENT_DATE + 90,
        'end_date', CURRENT_DATE + 91, 'rotation_type', 'off', 'crew_member', 'crew_a'))),
    format('SELECT public.manager_apply_rotation_batch(''[]''::jsonb, ARRAY[%L]::uuid[])', pg_temp.id('r_held')),
    format('SELECT public.manager_undo_rotation_batch(%L)', v_save->>'batch_id'),
    format('SELECT public.manager_delete_rotation(%L)', pg_temp.id('r_held')),
    format('SELECT public.manager_set_rotation_lock(%L, true)', pg_temp.id('r_held')),
    format('SELECT public.manager_set_rotation_lock(%L, false)', pg_temp.id('r_lockd')),
    format('SELECT public.manager_add_important_date(p_user_id => %L, p_date => CURRENT_DATE, p_label => ''X11'')', pg_temp.id('c')),
    format('SELECT public.manager_delete_important_date(%L)', v_date)
  ] LOOP
    PERFORM pg_temp.ok('a manager write while access is off worked: ' || v::text, pg_temp.try(v) <> 'ok');
  END LOOP;
  PERFORM pg_temp.as_admin();
  PERFORM pg_temp.ok('a refused write changed c''s rows',
    (SELECT count(*) FROM rotations WHERE user_id = pg_temp.id('c')) = 7
    AND pg_temp.rot('r_held')->>'end_date' = (CURRENT_DATE + 40)::text
    AND (pg_temp.rot('r_lockd')->>'locked')::boolean
    AND EXISTS (SELECT 1 FROM important_dates WHERE id = v_date));
END $b$);

SELECT pg_temp.expect('X-11c: the schedule shows the past to the day before, and the manager''s own days', $b$
DECLARE v JSONB; v_cut DATE;
BEGIN
  -- Written today, before the pause: a crew row and a day m schedules
  PERFORM pg_temp.as_user('c');
  INSERT INTO rotations (id, user_id, start_date, end_date, rotation_type, crew_member)
  VALUES (pg_temp.id('r_today'), pg_temp.id('c'), CURRENT_DATE - 20, CURRENT_DATE - 18, 'travel', 'crew_a');
  PERFORM pg_temp.as_admin();
  INSERT INTO rotations (id, user_id, start_date, end_date, rotation_type, crew_member, created_via)
  VALUES (pg_temp.id('r_new_held'), pg_temp.id('c'), CURRENT_DATE + 60, CURRENT_DATE + 62, 'off', 'crew_a', 'manager');
  v := pg_temp.schedule();
  PERFORM pg_temp.ok('with access on, the schedule isn''t all of c''s confirmed rows: ' || v::text,
    v ?& ARRAY['r_past', 'r_old', 'r_held', 'r_lockd', 'r_onb', 'r_today', 'r_new_held'] AND NOT v ? 'r_proj');

  PERFORM pg_temp.switch(false);
  v_cut := pg_temp.cut();
  PERFORM pg_temp.ok('the cut isn''t the UTC day before', v_cut = (now() AT TIME ZONE 'UTC')::date - 1);
  v := pg_temp.schedule();
  PERFORM pg_temp.ok('with access off, the schedule isn''t the past and m''s days: ' || v::text,
    v = jsonb_build_object(
      'r_past', CURRENT_DATE - 5,
      'r_old', LEAST(CURRENT_DATE + 10, v_cut),
      'r_held', CURRENT_DATE + 40,
      'r_lockd', CURRENT_DATE + 48));
END $b$);

SELECT pg_temp.expect('X-11c: a day the manager holds that changed on the pause day is hidden too', $b$
DECLARE v JSONB;
BEGIN
  -- A row c made, written on the pause day and locked by m after
  PERFORM pg_temp.as_user('m');
  PERFORM public.manager_set_rotation_lock(pg_temp.id('r_onb'), true);
  PERFORM pg_temp.switch(false);
  v := pg_temp.schedule();
  PERFORM pg_temp.ok('a held row written on the pause day was shown: ' || v::text, NOT v ? 'r_onb' AND v ? 'r_held');
  -- A pause that started 10 days ago: days written since are hidden
  UPDATE org_memberships SET manager_access_paused_at = now() - interval '10 days'
   WHERE org_id = pg_temp.id('org') AND user_id = pg_temp.id('c');
  UPDATE rotation_audit SET created_at = now() - interval '5 days' WHERE rotation_id = pg_temp.id('r_held');
  v := pg_temp.schedule();
  PERFORM pg_temp.ok('ten days in, the schedule isn''t the past before the pause day plus m''s days at full length: ' || v::text,
    v = jsonb_build_object('r_past', CURRENT_DATE - 5, 'r_lockd', CURRENT_DATE + 48));
END $b$);

-- Roles bound what a paused manager sees, as for an ended role: nothing from a role that
-- ended before c accepted, nothing before a role started, and no held day after it ended
SELECT pg_temp.expect('X-11c: while it''s off, only days inside c''s roles since accepting are shown', $b$
DECLARE v UUID[];
BEGIN
  UPDATE crew_assignments SET end_date = CURRENT_DATE - 10 WHERE id = pg_temp.id('role_c');
  INSERT INTO crew_assignments (id, position_id, user_id, start_date, end_date)
  VALUES (pg_temp.id('role_c_old'), pg_temp.id('p1'), pg_temp.id('c'), CURRENT_DATE - 200, CURRENT_DATE - 70);
  PERFORM pg_temp.as_user('m');
  PERFORM pg_temp.as_admin();
  INSERT INTO rotations (id, user_id, start_date, end_date, rotation_type, crew_member, created_via) VALUES
    (pg_temp.id('r_pre'), pg_temp.id('c'), CURRENT_DATE - 150, CURRENT_DATE - 140, 'onboard', 'crew_a', 'crew'),
    (pg_temp.id('r_gap'), pg_temp.id('c'), CURRENT_DATE - 58, CURRENT_DATE - 55, 'onboard', 'crew_a', 'crew');
  UPDATE rotation_audit SET created_at = now() - interval '160 days' WHERE rotation_id = pg_temp.id('r_pre');
  UPDATE rotation_audit SET created_at = now() - interval '59 days' WHERE rotation_id = pg_temp.id('r_gap');
  PERFORM pg_temp.switch(false);
  PERFORM pg_temp.as_user('m');
  SELECT array_agg(rotation_id) INTO v
    FROM public.get_vessel_rotations(pg_temp.id('v'), CURRENT_DATE - 300, CURRENT_DATE + 100)
   WHERE user_id = pg_temp.id('c');
  PERFORM pg_temp.as_admin();
  PERFORM pg_temp.ok('a day in the ended role wasn''t shown', pg_temp.id('r_past') = ANY(v));
  PERFORM pg_temp.ok('a day from a role that ended before c accepted was shown', NOT pg_temp.id('r_pre') = ANY(v));
  PERFORM pg_temp.ok('a day before c''s role started was shown', NOT pg_temp.id('r_gap') = ANY(v));
  PERFORM pg_temp.ok('a held day after c''s role ended was shown', NOT pg_temp.id('r_held') = ANY(v));
END $b$);

SELECT pg_temp.expect('X-11d: on again restores everything; off twice keeps the first time', $b$
DECLARE v JSONB; v_at TIMESTAMPTZ;
BEGIN
  PERFORM pg_temp.switch(false);
  UPDATE org_memberships SET manager_access_paused_at = now() - interval '3 days'
   WHERE org_id = pg_temp.id('org') AND user_id = pg_temp.id('c');
  v_at := pg_temp.switch(false);
  PERFORM pg_temp.ok('off again moved the time', v_at = now() - interval '3 days');
  PERFORM pg_temp.as_user('c');
  INSERT INTO rotations (id, user_id, start_date, end_date, rotation_type, crew_member)
  VALUES (pg_temp.id('r_while'), pg_temp.id('c'), CURRENT_DATE + 50, CURRENT_DATE + 52, 'off', 'crew_a');
  PERFORM pg_temp.ok('c''s row while off isn''t hidden', NOT pg_temp.schedule() ? 'r_while');
  v_at := pg_temp.switch(true);
  PERFORM pg_temp.ok('on didn''t return NULL', v_at IS NULL);
  v := pg_temp.reads();
  PERFORM pg_temp.ok('on again, m''s reads aren''t everything: ' || v::text,
    v = jsonb_build_object('manager', true, 'rotations', 7, 'audit', 7, 'acks', 1, 'dates', 1, 'share', 1));
  v := pg_temp.schedule();
  PERFORM pg_temp.ok('on again, the schedule isn''t everything: ' || v::text,
    v ?& ARRAY['r_past', 'r_old', 'r_held', 'r_lockd', 'r_onb', 'r_while'] AND v->>'r_old' = (CURRENT_DATE + 10)::text);
  PERFORM pg_temp.as_user('m');
  PERFORM public.manager_upsert_rotation(pg_temp.id('c'), CURRENT_DATE + 90, CURRENT_DATE + 91, 'off', 'crew_a');
END $b$);

SELECT pg_temp.expect('X-11e: only the crew member can change it', $b$
DECLARE v TEXT;
BEGIN
  PERFORM pg_temp.as_user('m');
  v := pg_temp.try(format('SELECT public.set_manager_access(%L, false)', pg_temp.id('org')));
  PERFORM pg_temp.ok('the manager (their own membership) got ' || v, v LIKE 'RT409%');
  v := pg_temp.try(format('UPDATE org_memberships SET manager_access_paused_at = now() WHERE user_id = %L', pg_temp.id('c')));
  PERFORM pg_temp.ok('the manager''s direct update got ' || v, v LIKE '42501%');
  PERFORM pg_temp.as_user('c');
  v := pg_temp.try(format('UPDATE org_memberships SET manager_access_paused_at = now() WHERE user_id = %L', pg_temp.id('c')));
  PERFORM pg_temp.ok('c''s direct update got ' || v, v LIKE '42501%');
  v := pg_temp.try(format('SELECT public.set_manager_access(%L, false)', gen_random_uuid()));
  PERFORM pg_temp.ok('an organisation they''re not in got ' || v, v LIKE 'RT409%');
  v := pg_temp.try(format('SELECT public.set_manager_access(%L, NULL)', pg_temp.id('org')));
  PERFORM pg_temp.ok('no value got ' || v, v LIKE '42501%');
  PERFORM pg_temp.as_user('e');
  v := pg_temp.try(format('SELECT public.set_manager_access(%L, false)', pg_temp.id('org')));
  PERFORM pg_temp.ok('a pending invite got ' || v, v LIKE 'RT409%');
  PERFORM set_config('request.jwt.claims', '', true);
  PERFORM set_config('role', 'anon', true);
  v := pg_temp.try(format('SELECT public.set_manager_access(%L, false)', pg_temp.id('org')));
  PERFORM pg_temp.ok('anon got ' || v, v LIKE '42501%');
  PERFORM pg_temp.as_admin();
  v := pg_temp.try(format('UPDATE org_memberships SET manager_access_paused_at = now() WHERE user_id = %L', pg_temp.id('e')));
  PERFORM pg_temp.ok('a pending row could be off: ' || v::text, v LIKE '23514%');
  v := pg_temp.try(format('UPDATE org_memberships SET manager_access_paused_at = now() WHERE user_id = %L', pg_temp.id('m')));
  PERFORM pg_temp.ok('a manager''s row could be off: ' || v::text, v LIKE '23514%');
  PERFORM pg_temp.ok('nothing is off',
    NOT EXISTS (SELECT 1 FROM org_memberships WHERE manager_access_paused_at IS NOT NULL));
END $b$);

SELECT pg_temp.expect('X-11f: while it''s off, only the manager''s own onboard days block the pair', $b$
DECLARE v TEXT;
BEGIN
  PERFORM pg_temp.as_user('m');
  v := pg_temp.try(format('SELECT public.manager_upsert_rotation(%L, CURRENT_DATE + 71, CURRENT_DATE + 72, ''onboard'', ''crew_a'')', pg_temp.id('d')));
  PERFORM pg_temp.ok('with access on, c''s crew-made onboard days didn''t block d: ' || v::text, v LIKE '%Partner-pair overlap%');
  PERFORM pg_temp.switch(false);
  PERFORM pg_temp.as_user('m');
  v := pg_temp.try(format('SELECT public.manager_upsert_rotation(%L, CURRENT_DATE + 20, CURRENT_DATE + 22, ''onboard'', ''crew_a'')', pg_temp.id('d')));
  PERFORM pg_temp.ok('over c''s manager-made onboard days got ' || v, v LIKE '%Partner-pair overlap%');
  v := pg_temp.try(format('SELECT public.manager_upsert_rotation(%L, CURRENT_DATE + 46, CURRENT_DATE + 46, ''onboard'', ''crew_a'')', pg_temp.id('d')));
  PERFORM pg_temp.ok('over c''s locked onboard day got ' || v, v LIKE '%Partner-pair overlap%');
  v := pg_temp.try(format('SELECT public.manager_upsert_rotation(%L, CURRENT_DATE + 71, CURRENT_DATE + 72, ''onboard'', ''crew_a'')', pg_temp.id('d')));
  PERFORM pg_temp.ok('over c''s crew-made onboard days got ' || v, v = 'ok');
  PERFORM pg_temp.as_admin();
  PERFORM pg_temp.ok('the pair check for d isn''t c''s position, or c''s still counts while off',
    public.managed_rotation_pair(pg_temp.id('d')) = pg_temp.id('p1')
    AND public.managed_rotation_pair(pg_temp.id('c')) IS NULL);
END $b$);

SELECT pg_temp.expect('X-11g: while it''s off, the manager''s days stay the manager''s on the crew side', $b$
DECLARE v_held JSONB := pg_temp.rot('r_held'); v_lockd JSONB := pg_temp.rot('r_lockd'); n INT;
BEGIN
  PERFORM pg_temp.switch(false);
  PERFORM pg_temp.as_user('c');
  PERFORM pg_temp.ok('c isn''t managed crew while off', public.is_managed_crew(pg_temp.id('c')));
  UPDATE rotations SET rotation_type = 'off', end_date = CURRENT_DATE + 30 WHERE id = pg_temp.id('r_held');
  UPDATE rotations SET locked = false, rotation_type = 'off' WHERE id = pg_temp.id('r_lockd');
  DELETE FROM rotations WHERE id IN (pg_temp.id('r_held'), pg_temp.id('r_lockd'));
  INSERT INTO rotations (id, user_id, start_date, end_date, rotation_type, crew_member, created_via)
  VALUES (pg_temp.id('r_forged'), pg_temp.id('c'), CURRENT_DATE + 95, CURRENT_DATE + 96, 'off', 'crew_a', 'manager');
  PERFORM public.clear_my_rotations(false);
  PERFORM pg_temp.as_admin();
  PERFORM pg_temp.ok('c changed a day m scheduled',
    (pg_temp.rot('r_held') - 'updated_at') = (v_held - 'updated_at'));
  PERFORM pg_temp.ok('c changed a day m locked',
    (pg_temp.rot('r_lockd') - 'updated_at') = (v_lockd - 'updated_at'));
  PERFORM pg_temp.ok('c saved a row marked as m''s', NOT EXISTS (SELECT 1 FROM rotations WHERE id = pg_temp.id('r_forged')));
  SELECT count(*) INTO n FROM rotations WHERE user_id = pg_temp.id('c') AND is_projected IS NOT TRUE;
  PERFORM pg_temp.ok('Reset All didn''t keep just m''s days: ' || n, n = 3
    AND EXISTS (SELECT 1 FROM rotations WHERE id = pg_temp.id('r_past')));
END $b$);

SELECT pg_temp.expect('X-11h: removed while off, the history kept stops the day before the pause', $b$
DECLARE v JSONB; v_cut DATE;
BEGIN
  PERFORM pg_temp.switch(false);
  UPDATE org_memberships SET manager_access_paused_at = now() - interval '10 days'
   WHERE org_id = pg_temp.id('org') AND user_id = pg_temp.id('c');
  v_cut := pg_temp.cut();
  PERFORM pg_temp.as_user('m');
  DELETE FROM org_memberships WHERE org_id = pg_temp.id('org') AND user_id = pg_temp.id('c');
  PERFORM pg_temp.as_admin();
  PERFORM pg_temp.ok('c''s membership wasn''t removed',
    NOT EXISTS (SELECT 1 FROM org_memberships WHERE org_id = pg_temp.id('org') AND user_id = pg_temp.id('c')));
  PERFORM pg_temp.ok('the kept history doesn''t stop the day before the pause',
    (SELECT until FROM removed_crew_history WHERE assignment_id = pg_temp.id('role_c')) = v_cut);
  v := pg_temp.schedule();
  PERFORM pg_temp.ok('as former crew, the schedule isn''t cut there: ' || v::text,
    v = jsonb_build_object('r_past', LEAST(CURRENT_DATE - 5, v_cut)));
END $b$);

SELECT pg_temp.expect('X-11i: accepting another organisation''s invite gives that organisation''s managers access', $b$
DECLARE v_id UUID; v_version UUID;
BEGIN
  INSERT INTO organizations (id, name, created_by) VALUES (pg_temp.id('org2'), 'X11 Org Two', pg_temp.id('m'));
  INSERT INTO org_memberships (org_id, user_id, role, accepted_at) VALUES
    (pg_temp.id('org2'), pg_temp.id('m'), 'manager', now() - interval '400 days');
  INSERT INTO vessels (id, org_id, name) VALUES (pg_temp.id('v2'), pg_temp.id('org2'), 'X11 Vessel Two');
  INSERT INTO crew_positions (id, vessel_id, title) VALUES (pg_temp.id('x1'), pg_temp.id('v2'), 'X11 x1');
  INSERT INTO org_memberships (org_id, user_id, role) VALUES (pg_temp.id('org2'), pg_temp.id('c'), 'crew');
  INSERT INTO crew_assignments (position_id, user_id, start_date) VALUES (pg_temp.id('x1'), pg_temp.id('c'), CURRENT_DATE);
  PERFORM pg_temp.switch(false);
  PERFORM pg_temp.ok('m has access while the invite is pending', NOT (pg_temp.reads()->>'manager')::boolean);
  SELECT m.id, m.invite_version INTO v_id, v_version FROM org_memberships m
   WHERE m.org_id = pg_temp.id('org2') AND m.user_id = pg_temp.id('c');
  PERFORM pg_temp.as_user('c');
  PERFORM pg_temp.ok('accepting failed', public.respond_to_org_invite(v_id, v_version, true) = 'accepted');
  PERFORM pg_temp.as_admin();
  PERFORM pg_temp.ok('accepting doesn''t start on',
    (SELECT manager_access_paused_at FROM org_memberships WHERE id = v_id) IS NULL);
  PERFORM pg_temp.ok('the other organisation''s manager has no access', (pg_temp.reads()->>'manager')::boolean);
END $b$);

DO $$
BEGIN
  IF EXISTS (SELECT 1 FROM x11_failed) THEN
    RAISE EXCEPTION 'X-11 FIXTURE FAILED:%', (SELECT string_agg(E'\n  - ' || label || ': ' || detail, '' ORDER BY ord) FROM x11_failed);
  END IF;
END $$;
ROLLBACK;
SELECT 'X11_OK';
SQL

# ---------------------------------------------------------------------------
# X-12 Fixture: crew leave an organisation (034)
#
# leave_organisation deletes the caller's own accepted crew membership, so the 025/033
# trigger ends their roles yesterday, deletes future ones and keeps the history. It's false
# for a manager's membership, a pending invite or no membership.
# ---------------------------------------------------------------------------
echo "==> Running X-12 fixture (leaving an organisation)..."

run_fixture "X-12" X12_OK "crew can leave an organisation, and the manager keeps the past" <<'SQL'
BEGIN;
CREATE TEMP TABLE x12_failed (ord SERIAL, label TEXT, detail TEXT);

CREATE FUNCTION pg_temp.id(p TEXT) RETURNS UUID LANGUAGE sql IMMUTABLE AS
$$ SELECT md5('x12-' || p)::uuid $$;

CREATE FUNCTION pg_temp.as_user(p TEXT) RETURNS VOID LANGUAGE plpgsql AS $$
BEGIN
  PERFORM set_config('request.jwt.claims', json_build_object('sub', pg_temp.id(p))::text, true);
  PERFORM set_config('role', 'authenticated', true);
END $$;

CREATE FUNCTION pg_temp.as_admin() RETURNS VOID LANGUAGE plpgsql AS $$
BEGIN
  PERFORM set_config('role', 'postgres', true);
END $$;

CREATE FUNCTION pg_temp.ok(p_label TEXT, p_pass BOOLEAN) RETURNS VOID LANGUAGE plpgsql AS $$
BEGIN
  IF p_pass IS NOT TRUE THEN RAISE EXCEPTION '%', p_label; END IF;
END $$;

-- leave_organisation as a user: its result, or the SQLSTATE it raised
CREATE FUNCTION pg_temp.leave(p_user TEXT, p_org UUID) RETURNS TEXT LANGUAGE plpgsql AS $$
DECLARE v TEXT;
BEGIN
  PERFORM pg_temp.as_user(p_user);
  v := public.leave_organisation(p_org)::text;
  PERFORM pg_temp.as_admin();
  RETURN v;
EXCEPTION WHEN OTHERS THEN
  PERFORM pg_temp.as_admin();
  RETURN SQLSTATE;
END $$;

CREATE FUNCTION pg_temp.expect(p_label TEXT, p_body TEXT) RETURNS VOID LANGUAGE plpgsql AS $$
BEGIN
  BEGIN
    EXECUTE 'DO $case$ ' || p_body || ' $case$';
    RAISE EXCEPTION 'undo the case' USING ERRCODE = 'X12OK';
  EXCEPTION WHEN OTHERS THEN
    IF SQLSTATE <> 'X12OK' THEN
      INSERT INTO x12_failed (label, detail) VALUES (p_label, SQLSTATE || ' ' || SQLERRM);
    END IF;
  END;
END $$;

-- m manages org. c is accepted crew with a current role and a future one, and a day m
-- scheduled. e is pending.
DO $$
BEGIN
  INSERT INTO auth.users (id, email, encrypted_password, email_confirmed_at, created_at, updated_at, raw_app_meta_data, raw_user_meta_data, aud, role)
  SELECT pg_temp.id(n), 'x12-' || n || '-test@example.com', 'x', now(), now(), now(), '{}', '{}', 'authenticated', 'authenticated'
  FROM unnest(ARRAY['m', 'c', 'e']) n;
  INSERT INTO organizations (id, name, created_by) VALUES (pg_temp.id('org'), 'X12 Org', pg_temp.id('m'));
  INSERT INTO org_memberships (org_id, user_id, role, accepted_at) VALUES
    (pg_temp.id('org'), pg_temp.id('m'), 'manager', now() - interval '400 days'),
    (pg_temp.id('org'), pg_temp.id('c'), 'crew', now() - interval '60 days'),
    (pg_temp.id('org'), pg_temp.id('e'), 'crew', NULL);
  INSERT INTO vessels (id, org_id, name) VALUES (pg_temp.id('v'), pg_temp.id('org'), 'X12 Vessel');
  INSERT INTO crew_positions (id, vessel_id, title) VALUES
    (pg_temp.id('p1'), pg_temp.id('v'), 'X12 p1'),
    (pg_temp.id('p2'), pg_temp.id('v'), 'X12 p2');
  INSERT INTO crew_assignments (id, position_id, user_id, start_date, end_date) VALUES
    (pg_temp.id('role_c'), pg_temp.id('p1'), pg_temp.id('c'), CURRENT_DATE - 50, CURRENT_DATE + 9),
    (pg_temp.id('role_c2'), pg_temp.id('p2'), pg_temp.id('c'), CURRENT_DATE + 10, NULL),
    (pg_temp.id('role_e'), pg_temp.id('p1'), pg_temp.id('e'), CURRENT_DATE - 50, NULL);
  -- Written as m, so the audit log has an actor
  PERFORM pg_temp.as_user('m');
  PERFORM pg_temp.as_admin();
  INSERT INTO rotations (id, user_id, start_date, end_date, rotation_type, crew_member, is_projected, created_via, locked) VALUES
    (pg_temp.id('r_held'), pg_temp.id('c'), CURRENT_DATE + 5, CURRENT_DATE + 15, 'onboard', 'crew_a', false, 'manager', true);
END $$;

SELECT pg_temp.expect('crew leave: roles end yesterday, future ones go, history is kept', $b$
DECLARE v TEXT;
BEGIN
  PERFORM pg_temp.as_user('c');
  PERFORM pg_temp.ok('c isn''t managed crew to start with', public.is_managed_crew(pg_temp.id('c')));
  PERFORM pg_temp.as_admin();
  v := pg_temp.leave('c', pg_temp.id('org'));
  PERFORM pg_temp.ok('leaving gave ' || v, v = 'true');
  PERFORM pg_temp.ok('the membership is still there',
    NOT EXISTS (SELECT 1 FROM org_memberships WHERE org_id = pg_temp.id('org') AND user_id = pg_temp.id('c')));
  PERFORM pg_temp.ok('the current role didn''t end yesterday',
    (SELECT end_date FROM crew_assignments WHERE id = pg_temp.id('role_c')) = CURRENT_DATE - 1);
  PERFORM pg_temp.ok('the future role is still there', NOT EXISTS (SELECT 1 FROM crew_assignments WHERE id = pg_temp.id('role_c2')));
  PERFORM pg_temp.ok('the history isn''t kept to yesterday',
    (SELECT until FROM removed_crew_history WHERE assignment_id = pg_temp.id('role_c')) = CURRENT_DATE - 1);
  PERFORM pg_temp.as_user('c');
  PERFORM pg_temp.ok('c is still managed crew', NOT public.is_managed_crew(pg_temp.id('c')));
  DELETE FROM rotations WHERE id = pg_temp.id('r_held');
  PERFORM pg_temp.as_admin();
  PERFORM pg_temp.ok('the day m locked isn''t c''s after leaving', NOT EXISTS (SELECT 1 FROM rotations WHERE id = pg_temp.id('r_held')));
  v := pg_temp.leave('c', pg_temp.id('org'));
  PERFORM pg_temp.ok('leaving again gave ' || v, v = 'false');
END $b$);

SELECT pg_temp.expect('leaving while off keeps history to the day before the pause', $b$
DECLARE v TEXT;
BEGIN
  PERFORM pg_temp.as_user('c');
  PERFORM public.set_manager_access(pg_temp.id('org'), false);
  PERFORM pg_temp.as_admin();
  UPDATE org_memberships SET manager_access_paused_at = now() - interval '10 days'
   WHERE org_id = pg_temp.id('org') AND user_id = pg_temp.id('c');
  v := pg_temp.leave('c', pg_temp.id('org'));
  PERFORM pg_temp.ok('leaving gave ' || v, v = 'true');
  PERFORM pg_temp.ok('the history isn''t kept to the day before the pause',
    (SELECT until FROM removed_crew_history WHERE assignment_id = pg_temp.id('role_c'))
      = ((now() - interval '10 days') AT TIME ZONE 'UTC')::date - 1);
END $b$);

SELECT pg_temp.expect('managers, pending invites and strangers can''t leave this way', $b$
DECLARE v TEXT;
BEGIN
  v := pg_temp.leave('m', pg_temp.id('org'));
  PERFORM pg_temp.ok('a manager leaving gave ' || v, v = 'false');
  v := pg_temp.leave('e', pg_temp.id('org'));
  PERFORM pg_temp.ok('a pending invite leaving gave ' || v, v = 'false');
  v := pg_temp.leave('c', gen_random_uuid());
  PERFORM pg_temp.ok('an organisation they''re not in gave ' || v, v = 'false');
  v := pg_temp.leave('c', NULL);
  PERFORM pg_temp.ok('no organisation gave ' || v, v = '42501');
  PERFORM pg_temp.ok('a membership went',
    (SELECT count(*) FROM org_memberships WHERE org_id = pg_temp.id('org')) = 3);
  PERFORM pg_temp.ok('a role changed',
    (SELECT end_date FROM crew_assignments WHERE id = pg_temp.id('role_c')) = CURRENT_DATE + 9
    AND EXISTS (SELECT 1 FROM crew_assignments WHERE id = pg_temp.id('role_c2')));
END $b$);

SELECT pg_temp.expect('invited again after leaving, accepting starts with access on', $b$
DECLARE v_id UUID; v_version UUID; v TEXT;
BEGIN
  PERFORM pg_temp.as_user('c');
  PERFORM public.set_manager_access(pg_temp.id('org'), false);
  PERFORM pg_temp.as_admin();
  v := pg_temp.leave('c', pg_temp.id('org'));
  PERFORM pg_temp.ok('leaving gave ' || v, v = 'true');
  PERFORM pg_temp.as_user('m');
  INSERT INTO org_memberships (org_id, user_id, role) VALUES (pg_temp.id('org'), pg_temp.id('c'), 'crew');
  PERFORM pg_temp.as_admin();
  SELECT m.id, m.invite_version INTO v_id, v_version FROM org_memberships m
   WHERE m.org_id = pg_temp.id('org') AND m.user_id = pg_temp.id('c');
  PERFORM pg_temp.as_user('c');
  PERFORM pg_temp.ok('accepting failed', public.respond_to_org_invite(v_id, v_version, true) = 'accepted');
  PERFORM pg_temp.as_admin();
  PERFORM pg_temp.ok('accepting didn''t start with access on',
    (SELECT manager_access_paused_at FROM org_memberships WHERE id = v_id) IS NULL);
END $b$);

DO $$
BEGIN
  IF EXISTS (SELECT 1 FROM x12_failed) THEN
    RAISE EXCEPTION 'X-12 FIXTURE FAILED:%', (SELECT string_agg(E'\n  - ' || label || ': ' || detail, '' ORDER BY ord) FROM x12_failed);
  END IF;
END $$;
ROLLBACK;
SELECT 'X12_OK';
SQL

# ---------------------------------------------------------------------------
# X-13 Fixture: agreed locks (035)
#
# A person, or both people in a partner link, can lock a date range of their confirmed
# days. Only lock_agreed_range and unlock_agreed_range write agreed_locks; the person and
# their partner read it. While a range is locked, direct writes (the crew app and partners)
# can't add, change, delete or clear confirmed days in it: as 031 does, they keep the
# server's copy or are skipped. Projections are never locked. It's a separate marker from
# the manager's lock: managers never see it and are never stopped by it.
# ---------------------------------------------------------------------------
echo "==> Running X-13 fixture (agreed locks)..."

run_fixture "X-13" X13_OK "agreed-locked days can't be changed by direct writes until unlocked" <<'SQL'
BEGIN;
CREATE TEMP TABLE x13_failed (ord SERIAL, label TEXT, detail TEXT);

CREATE FUNCTION pg_temp.id(p TEXT) RETURNS UUID LANGUAGE sql IMMUTABLE AS
$$ SELECT md5('x13-' || p)::uuid $$;

CREATE FUNCTION pg_temp.as_user(p TEXT) RETURNS VOID LANGUAGE plpgsql AS $$
BEGIN
  PERFORM set_config('request.jwt.claims', json_build_object('sub', pg_temp.id(p))::text, true);
  PERFORM set_config('role', 'authenticated', true);
END $$;

CREATE FUNCTION pg_temp.as_anon() RETURNS VOID LANGUAGE plpgsql AS $$
BEGIN
  PERFORM set_config('request.jwt.claims', '', true);
  PERFORM set_config('role', 'anon', true);
END $$;

CREATE FUNCTION pg_temp.as_admin() RETURNS VOID LANGUAGE plpgsql AS $$
BEGIN
  PERFORM set_config('role', 'postgres', true);
END $$;

CREATE FUNCTION pg_temp.ok(p_label TEXT, p_pass BOOLEAN) RETURNS VOID LANGUAGE plpgsql AS $$
BEGIN
  IF p_pass IS NOT TRUE THEN RAISE EXCEPTION '%', p_label; END IF;
END $$;

-- Runs a statement as the current user: 'ok', or the SQLSTATE and message it raised
CREATE FUNCTION pg_temp.try(p_sql TEXT) RETURNS TEXT LANGUAGE plpgsql AS $$
BEGIN
  EXECUTE p_sql;
  RETURN 'ok';
EXCEPTION WHEN OTHERS THEN
  RETURN SQLSTATE || ' ' || SQLERRM;
END $$;

-- The number of rows a statement returns, run as the current user
CREATE FUNCTION pg_temp.n(p_sql TEXT) RETURNS INT LANGUAGE plpgsql AS $$
DECLARE v INT;
BEGIN
  EXECUTE 'SELECT count(*)::int FROM (' || p_sql || ') q' INTO v;
  RETURN v;
END $$;

CREATE FUNCTION pg_temp.d(p INT) RETURNS DATE LANGUAGE sql AS $$ SELECT CURRENT_DATE + p $$;

-- A row as it is on the server, read as the database owner
CREATE FUNCTION pg_temp.rot(p_key TEXT) RETURNS JSONB LANGUAGE sql AS $$
  SELECT to_jsonb(r) FROM public.rotations r WHERE r.id = pg_temp.id(p_key)
$$;

-- Adds a row as a user (p_by) for its owner (p_for); true if it was saved
CREATE FUNCTION pg_temp.add(p_by TEXT, p_key TEXT, p_for TEXT, p_start INT, p_end INT, p_projected BOOLEAN DEFAULT false)
RETURNS BOOLEAN LANGUAGE plpgsql AS $$
DECLARE v BOOLEAN;
BEGIN
  PERFORM pg_temp.as_user(p_by);
  INSERT INTO rotations (id, user_id, start_date, end_date, rotation_type, crew_member, is_projected)
  VALUES (pg_temp.id(p_key), pg_temp.id(p_for), pg_temp.d(p_start), pg_temp.d(p_end), 'off', 'crew_a', p_projected);
  PERFORM pg_temp.as_admin();
  SELECT EXISTS (SELECT 1 FROM rotations WHERE id = pg_temp.id(p_key)) INTO v;
  RETURN v;
END $$;

-- Turns the user triggers of rotations and profiles off or on, to set times the triggers would
-- otherwise overwrite. Needs only table ownership (CI's postgres role isn't a superuser, so
-- session_replication_role isn't allowed there). DDL is transactional, so a failed case
-- rolls it back too.
CREATE FUNCTION pg_temp.triggers(p_on BOOLEAN) RETURNS VOID LANGUAGE plpgsql AS $$
BEGIN
  PERFORM set_config('role', 'postgres', true);
  IF p_on THEN
    ALTER TABLE public.rotations ENABLE TRIGGER USER;
    ALTER TABLE public.profiles ENABLE TRIGGER USER;
  ELSE
    ALTER TABLE public.rotations DISABLE TRIGGER USER;
    ALTER TABLE public.profiles DISABLE TRIGGER USER;
  END IF;
END $$;

-- Changes a row as a user; true if the server kept its copy (dated now), false if the
-- change was saved
CREATE FUNCTION pg_temp.kept(p_by TEXT, p_key TEXT, p_set TEXT) RETURNS BOOLEAN LANGUAGE plpgsql AS $$
DECLARE v_before JSONB; v_after JSONB;
BEGIN
  PERFORM pg_temp.as_admin();
  v_before := pg_temp.rot(p_key);
  PERFORM pg_temp.triggers(false);
  UPDATE rotations SET updated_at = now() - interval '1 day' WHERE id = pg_temp.id(p_key);
  PERFORM pg_temp.triggers(true);
  PERFORM pg_temp.as_user(p_by);
  EXECUTE format('UPDATE rotations SET %s WHERE id = %L', p_set, pg_temp.id(p_key));
  PERFORM pg_temp.as_admin();
  v_after := pg_temp.rot(p_key);
  IF (v_after - 'updated_at') = (v_before - 'updated_at') THEN
    IF (v_after->>'updated_at')::timestamptz <> now() THEN
      RAISE EXCEPTION 'the server kept its copy of % but didn''t date it now', p_key;
    END IF;
    RETURN true;
  END IF;
  RETURN false;
END $$;

-- Locks a range as a user: the rows it returned
CREATE FUNCTION pg_temp.lock(p_by TEXT, p_start INT, p_end INT) RETURNS SETOF public.agreed_locks LANGUAGE plpgsql AS $$
BEGIN
  PERFORM pg_temp.as_user(p_by);
  RETURN QUERY SELECT * FROM public.lock_agreed_range(pg_temp.d(p_start), pg_temp.d(p_end));
  PERFORM pg_temp.as_admin();
END $$;

-- The group of a person's lock that starts on a day
CREATE FUNCTION pg_temp.grp(p_user TEXT, p_start INT) RETURNS UUID LANGUAGE sql AS $$
  SELECT group_id FROM public.agreed_locks WHERE user_id = pg_temp.id(p_user) AND start_date = CURRENT_DATE + p_start
$$;

CREATE FUNCTION pg_temp.expect(p_label TEXT, p_body TEXT) RETURNS VOID LANGUAGE plpgsql AS $$
BEGIN
  BEGIN
    EXECUTE 'DO $case$ ' || p_body || ' $case$';
    RAISE EXCEPTION 'undo the case' USING ERRCODE = 'X13OK';
  EXCEPTION WHEN OTHERS THEN
    IF SQLSTATE <> 'X13OK' THEN
      INSERT INTO x13_failed (label, detail) VALUES (p_label, SQLSTATE || ' ' || SQLERRM);
    END IF;
  END;
  PERFORM pg_temp.as_admin();
  PERFORM pg_temp.triggers(true);
END $$;

-- a and b are partners. a is crew managed by m. c is someone else, and s has no partner.
-- a's rows: a_span runs into the lock from both sides, a_in is inside it, a_out is after it,
-- a_proj is a projection inside it. b_in is b's, inside it. Then a locks days 10..20 for
-- both of them.
DO $$
BEGIN
  INSERT INTO auth.users (id, email, encrypted_password, email_confirmed_at, created_at, updated_at, raw_app_meta_data, raw_user_meta_data, aud, role)
  SELECT pg_temp.id(n), 'x13-' || n || '-test@example.com', 'x', now(), now(), now(), '{}', '{}', 'authenticated', 'authenticated'
  FROM unnest(ARRAY['a', 'b', 'c', 'm', 's']) n;
  INSERT INTO profiles (id) SELECT pg_temp.id(n) FROM unnest(ARRAY['a', 'b', 'c', 'm', 's']) n ON CONFLICT (id) DO NOTHING;
  INSERT INTO partnerships (inviter_id, invitee_id, status) VALUES (pg_temp.id('a'), pg_temp.id('b'), 'accepted');
  INSERT INTO organizations (id, name, created_by) VALUES (pg_temp.id('org'), 'X13 Org', pg_temp.id('m'));
  INSERT INTO org_memberships (org_id, user_id, role, accepted_at) VALUES
    (pg_temp.id('org'), pg_temp.id('m'), 'manager', now() - interval '400 days'),
    (pg_temp.id('org'), pg_temp.id('a'), 'crew', now() - interval '60 days');
  INSERT INTO vessels (id, org_id, name) VALUES (pg_temp.id('v'), pg_temp.id('org'), 'X13 Vessel');
  INSERT INTO crew_positions (id, vessel_id, title) VALUES (pg_temp.id('p1'), pg_temp.id('v'), 'X13 p1');
  INSERT INTO crew_assignments (id, position_id, user_id, start_date) VALUES
    (pg_temp.id('role_a'), pg_temp.id('p1'), pg_temp.id('a'), CURRENT_DATE - 50);

  PERFORM pg_temp.as_user('a');
  PERFORM pg_temp.as_admin();
  INSERT INTO rotations (id, user_id, start_date, end_date, rotation_type, crew_member, is_projected) VALUES
    (pg_temp.id('a_span'), pg_temp.id('a'), CURRENT_DATE + 5, CURRENT_DATE + 30, 'onboard', 'crew_a', false),
    (pg_temp.id('a_in'), pg_temp.id('a'), CURRENT_DATE + 12, CURRENT_DATE + 14, 'off', 'crew_a', false),
    (pg_temp.id('a_out'), pg_temp.id('a'), CURRENT_DATE + 40, CURRENT_DATE + 42, 'off', 'crew_a', false),
    (pg_temp.id('a_proj'), pg_temp.id('a'), CURRENT_DATE + 12, CURRENT_DATE + 13, 'off', 'crew_a', true),
    (pg_temp.id('b_in'), pg_temp.id('b'), CURRENT_DATE + 10, CURRENT_DATE + 20, 'onboard', 'crew_b', false);
  PERFORM pg_temp.lock('a', 10, 20);
END $$;

-- ── a: the table and its functions ──────────────────────────────────────────
SELECT pg_temp.expect('X-13a: a lock is one row each for a and b, readable only by them', $b$
DECLARE v TEXT;
BEGIN
  PERFORM pg_temp.ok('the lock isn''t a row each for a and b, locked by a, sharing a group',
    (SELECT count(*) = 2 AND count(DISTINCT group_id) = 1 AND bool_and(locked_by = pg_temp.id('a'))
            AND bool_and(start_date = pg_temp.d(10) AND end_date = pg_temp.d(20))
            AND bool_and(unlocked_at IS NULL AND unlocked_by IS NULL)
            AND array_agg(user_id ORDER BY user_id) = (SELECT array_agg(u ORDER BY u) FROM unnest(ARRAY[pg_temp.id('a'), pg_temp.id('b')]) u)
       FROM agreed_locks));
  PERFORM pg_temp.as_user('a');
  PERFORM pg_temp.ok('a doesn''t read both rows', pg_temp.n('SELECT 1 FROM agreed_locks') = 2);
  PERFORM pg_temp.as_user('b');
  PERFORM pg_temp.ok('b doesn''t read both rows', pg_temp.n('SELECT 1 FROM agreed_locks') = 2);
  PERFORM pg_temp.ok('b''s ranges for a aren''t the lock', pg_temp.n(format('SELECT 1 FROM agreed_lock_ranges(%L)', pg_temp.id('a'))) = 1);
  PERFORM pg_temp.as_user('c');
  PERFORM pg_temp.ok('someone else reads the lock', pg_temp.n('SELECT 1 FROM agreed_locks') = 0);
  PERFORM pg_temp.ok('someone else gets a''s ranges', pg_temp.n(format('SELECT 1 FROM agreed_lock_ranges(%L)', pg_temp.id('a'))) = 0);
  PERFORM pg_temp.as_user('m');
  PERFORM pg_temp.ok('a''s manager reads the lock', pg_temp.n('SELECT 1 FROM agreed_locks') = 0);
  PERFORM pg_temp.as_anon();
  v := pg_temp.try('SELECT count(*) FROM agreed_locks');
  PERFORM pg_temp.ok('anon reading the locks got ' || v, v LIKE '42501%');
  PERFORM pg_temp.as_user('a');
  v := pg_temp.try(format('INSERT INTO agreed_locks (group_id, user_id, start_date, end_date) VALUES (gen_random_uuid(), %L, CURRENT_DATE, CURRENT_DATE)', pg_temp.id('a')));
  PERFORM pg_temp.ok('a direct insert got ' || v, v LIKE '42501%');
  v := pg_temp.try('UPDATE agreed_locks SET unlocked_at = now(), unlocked_by = user_id');
  PERFORM pg_temp.ok('a direct update got ' || v, v LIKE '42501%');
  v := pg_temp.try('DELETE FROM agreed_locks');
  PERFORM pg_temp.ok('a direct delete got ' || v, v LIKE '42501%');
  PERFORM pg_temp.as_admin();
  PERFORM pg_temp.ok('the functions aren''t for the right roles',
    has_function_privilege('authenticated', 'public.lock_agreed_range(date, date)', 'EXECUTE')
    AND has_function_privilege('authenticated', 'public.unlock_agreed_range(uuid)', 'EXECUTE')
    AND has_function_privilege('authenticated', 'public.agreed_lock_ranges(uuid)', 'EXECUTE')
    AND NOT has_function_privilege('anon', 'public.lock_agreed_range(date, date)', 'EXECUTE')
    AND NOT has_function_privilege('anon', 'public.unlock_agreed_range(uuid)', 'EXECUTE')
    AND NOT has_function_privilege('anon', 'public.agreed_lock_ranges(uuid)', 'EXECUTE')
    AND NOT has_table_privilege('anon', 'public.agreed_locks', 'SELECT')
    AND NOT has_table_privilege('authenticated', 'public.agreed_locks', 'INSERT')
    AND NOT has_table_privilege('authenticated', 'public.agreed_locks', 'UPDATE')
    AND NOT has_table_privilege('authenticated', 'public.agreed_locks', 'DELETE'));
  PERFORM pg_temp.ok('agreed_locks isn''t in the realtime publication, with RLS on',
    EXISTS (SELECT 1 FROM pg_publication_tables WHERE pubname = 'supabase_realtime'
             AND schemaname = 'public' AND tablename = 'agreed_locks')
    AND (SELECT relrowsecurity FROM pg_class WHERE oid = 'public.agreed_locks'::regclass));
  v := pg_temp.try(format('INSERT INTO agreed_locks (group_id, user_id, start_date, end_date, unlocked_by) VALUES (gen_random_uuid(), %L, CURRENT_DATE, CURRENT_DATE, %L)', pg_temp.id('c'), pg_temp.id('c')));
  PERFORM pg_temp.ok('an unlock with no time got ' || v, v LIKE '23514%');
  v := pg_temp.try(format('INSERT INTO agreed_locks (group_id, user_id, start_date, end_date) VALUES (gen_random_uuid(), %L, CURRENT_DATE, CURRENT_DATE - 1)', pg_temp.id('c')));
  PERFORM pg_temp.ok('a range ending before it starts got ' || v, v LIKE '23514%');
END $b$);

SELECT pg_temp.expect('X-13a: locking refuses overlaps, bad ranges and anon', $b$
DECLARE v TEXT;
BEGIN
  PERFORM pg_temp.as_user('a');
  v := pg_temp.try('SELECT public.lock_agreed_range(CURRENT_DATE + 18, CURRENT_DATE + 25)');
  PERFORM pg_temp.ok('an overlapping lock got ' || v, v LIKE 'RT409%Already locked%');
  PERFORM pg_temp.as_user('b');
  v := pg_temp.try('SELECT public.lock_agreed_range(CURRENT_DATE + 1, CURRENT_DATE + 10)');
  PERFORM pg_temp.ok('the partner''s overlapping lock got ' || v, v LIKE 'RT409%');
  v := pg_temp.try('SELECT public.lock_agreed_range(CURRENT_DATE + 100, CURRENT_DATE + 466)');
  PERFORM pg_temp.ok('a range over a year got ' || v, v LIKE '22023%');
  v := pg_temp.try('SELECT public.lock_agreed_range(CURRENT_DATE + 100, CURRENT_DATE + 99)');
  PERFORM pg_temp.ok('a range ending before it starts got ' || v, v LIKE '22023%');
  v := pg_temp.try('SELECT public.lock_agreed_range(NULL, CURRENT_DATE + 99)');
  PERFORM pg_temp.ok('no start got ' || v, v LIKE '22023%');
  v := pg_temp.try('SELECT public.lock_agreed_range(CURRENT_DATE + 100, CURRENT_DATE + 465)');
  PERFORM pg_temp.ok('a range of 366 days got ' || v, v = 'ok');
  v := pg_temp.try('SELECT public.lock_agreed_range(CURRENT_DATE - 400, CURRENT_DATE - 390)');
  PERFORM pg_temp.ok('a past range got ' || v, v = 'ok');
  PERFORM pg_temp.as_anon();
  v := pg_temp.try('SELECT public.lock_agreed_range(CURRENT_DATE + 600, CURRENT_DATE + 601)');
  PERFORM pg_temp.ok('anon locking got ' || v, v LIKE '42501%');
  PERFORM pg_temp.as_admin();
  PERFORM pg_temp.ok('the refused locks left rows', (SELECT count(*) FROM agreed_locks) = 6);
END $b$);

-- ── b: new rows ─────────────────────────────────────────────────────────────
SELECT pg_temp.expect('X-13b: a new confirmed row on locked days isn''t saved', $b$
BEGIN
  PERFORM pg_temp.ok('a row inside the lock was saved', NOT pg_temp.add('a', 'n_in', 'a', 15, 16));
  PERFORM pg_temp.ok('a row over the lock''s first day was saved', NOT pg_temp.add('a', 'n_edge', 'a', 8, 10));
  PERFORM pg_temp.ok('a row over the lock''s last day was saved', NOT pg_temp.add('a', 'n_edge2', 'a', 20, 22));
  PERFORM pg_temp.ok('a row the partner adds inside a''s lock was saved', NOT pg_temp.add('b', 'n_partner', 'a', 11, 11));
  PERFORM pg_temp.ok('a row a adds inside b''s lock was saved', NOT pg_temp.add('a', 'n_for_b', 'b', 11, 11));
  PERFORM pg_temp.ok('a day just before the lock wasn''t saved', pg_temp.add('a', 'n_before', 'a', 9, 9));
  PERFORM pg_temp.ok('a day just after the lock wasn''t saved', pg_temp.add('a', 'n_after', 'a', 21, 21));
  PERFORM pg_temp.ok('a projection inside the lock wasn''t saved', pg_temp.add('a', 'n_proj', 'a', 15, 16, true));
  PERFORM pg_temp.ok('someone with no lock couldn''t add a row', pg_temp.add('s', 'n_s', 's', 15, 16));
END $b$);

SELECT pg_temp.expect('X-13b: an upload of a row already on the server follows the update rules', $b$
DECLARE v_before JSONB := pg_temp.rot('a_in');
BEGIN
  PERFORM pg_temp.as_user('a');
  INSERT INTO rotations (id, user_id, start_date, end_date, rotation_type, crew_member, is_projected)
  VALUES (pg_temp.id('a_in'), pg_temp.id('a'), pg_temp.d(12), pg_temp.d(14), 'onboard', 'crew_a', false)
  ON CONFLICT (id) DO UPDATE SET rotation_type = EXCLUDED.rotation_type;
  INSERT INTO rotations (id, user_id, start_date, end_date, rotation_type, crew_member, is_projected)
  VALUES (pg_temp.id('a_out'), pg_temp.id('a'), pg_temp.d(40), pg_temp.d(42), 'onboard', 'crew_a', false)
  ON CONFLICT (id) DO UPDATE SET rotation_type = EXCLUDED.rotation_type;
  PERFORM pg_temp.as_admin();
  PERFORM pg_temp.ok('the upload changed a locked row', (pg_temp.rot('a_in') - 'updated_at') = (v_before - 'updated_at'));
  PERFORM pg_temp.ok('the upload didn''t change a row outside the lock', pg_temp.rot('a_out')->>'rotation_type' = 'onboard');
END $b$);

-- ── c: changes ──────────────────────────────────────────────────────────────
SELECT pg_temp.expect('X-13c: locked days of a row stay as they are; days outside can change', $b$
BEGIN
  PERFORM pg_temp.ok('trimming a row''s days after the lock was refused', NOT pg_temp.kept('a', 'a_span', 'end_date = CURRENT_DATE + 25'));
  PERFORM pg_temp.ok('trimming a row''s days before the lock was refused', NOT pg_temp.kept('a', 'a_span', 'start_date = CURRENT_DATE + 8'));
  PERFORM pg_temp.ok('trimming into the lock was saved', pg_temp.kept('a', 'a_span', 'start_date = CURRENT_DATE + 12'));
  PERFORM pg_temp.ok('a new type for a row on locked days was saved', pg_temp.kept('a', 'a_span', 'rotation_type = ''off'''));
  PERFORM pg_temp.ok('new notes for a row on locked days were saved', pg_temp.kept('a', 'a_span', 'notes = ''x'''));
  PERFORM pg_temp.ok('a new type inside the lock was saved', pg_temp.kept('a', 'a_in', 'rotation_type = ''onboard'''));
  PERFORM pg_temp.ok('the partner''s change inside the lock was saved', pg_temp.kept('b', 'a_in', 'rotation_type = ''onboard'''));
  PERFORM pg_temp.ok('a row moved into the lock was saved', pg_temp.kept('a', 'a_out', 'start_date = CURRENT_DATE + 18, end_date = CURRENT_DATE + 19'));
  PERFORM pg_temp.ok('a row grown into the lock was saved', pg_temp.kept('a', 'a_out', 'start_date = CURRENT_DATE + 20'));
  PERFORM pg_temp.ok('a locked row made a projection was saved', pg_temp.kept('a', 'a_in', 'is_projected = true'));
  PERFORM pg_temp.ok('a projection inside the lock made confirmed was saved', pg_temp.kept('a', 'a_proj', 'is_projected = false'));
  PERFORM pg_temp.ok('a projection inside the lock couldn''t change', NOT pg_temp.kept('a', 'a_proj', 'rotation_type = ''onboard'''));
  PERFORM pg_temp.ok('a projection inside the lock couldn''t be confirmed outside it',
    NOT pg_temp.kept('a', 'a_proj', 'is_projected = false, start_date = CURRENT_DATE + 21, end_date = CURRENT_DATE + 22'));
  PERFORM pg_temp.ok('a row outside the lock couldn''t change', NOT pg_temp.kept('a', 'a_out', 'rotation_type = ''onboard'''));
  PERFORM pg_temp.ok('b''s row inside b''s lock changed', pg_temp.kept('b', 'b_in', 'end_date = CURRENT_DATE + 15'));
  PERFORM pg_temp.ok('a refused change was written to the audit log',
    NOT EXISTS (SELECT 1 FROM rotation_audit WHERE rotation_id = pg_temp.id('a_in') AND action = 'UPDATE'));
END $b$);

SELECT pg_temp.expect('X-13c: a row over two locks can''t be split between them', $b$
DECLARE v_before JSONB;
BEGIN
  PERFORM pg_temp.as_user('a');
  INSERT INTO rotations (id, user_id, start_date, end_date, rotation_type, crew_member)
  VALUES (pg_temp.id('a_long'), pg_temp.id('a'), pg_temp.d(100), pg_temp.d(130), 'onboard', 'crew_a');
  PERFORM pg_temp.lock('a', 105, 107);
  PERFORM pg_temp.lock('a', 120, 122);
  v_before := pg_temp.rot('a_long');
  PERFORM pg_temp.ok('splitting around day 115 kept the first piece', pg_temp.kept('a', 'a_long', 'end_date = CURRENT_DATE + 114'));
  PERFORM pg_temp.ok('the second piece was saved', NOT pg_temp.add('a', 'a_long2', 'a', 116, 130));
  PERFORM pg_temp.ok('trimming between the locks was refused', NOT pg_temp.kept('a', 'a_long', 'start_date = CURRENT_DATE + 101'));
END $b$);

-- ── d: deletes ──────────────────────────────────────────────────────────────
SELECT pg_temp.expect('X-13d: confirmed rows on locked days can''t be deleted', $b$
BEGIN
  PERFORM pg_temp.as_user('a');
  DELETE FROM rotations WHERE id IN (pg_temp.id('a_in'), pg_temp.id('a_span'));
  PERFORM pg_temp.as_admin();
  PERFORM pg_temp.ok('a locked row was deleted', pg_temp.rot('a_in') IS NOT NULL AND pg_temp.rot('a_span') IS NOT NULL);
  PERFORM pg_temp.as_user('a');
  DELETE FROM rotations WHERE id IN (pg_temp.id('a_out'), pg_temp.id('a_proj'));
  PERFORM pg_temp.as_admin();
  PERFORM pg_temp.ok('a row outside the lock or a projection wasn''t deleted', pg_temp.rot('a_out') IS NULL AND pg_temp.rot('a_proj') IS NULL);
  -- Clear Future: every row from today
  PERFORM pg_temp.as_user('b');
  DELETE FROM rotations WHERE user_id = pg_temp.id('b') AND start_date >= CURRENT_DATE;
  PERFORM pg_temp.as_admin();
  PERFORM pg_temp.ok('Clear Future deleted b''s locked row', pg_temp.rot('b_in') IS NOT NULL);
  PERFORM pg_temp.ok('a refused delete was written to the audit log',
    NOT EXISTS (SELECT 1 FROM rotation_audit WHERE rotation_id IN (pg_temp.id('a_in'), pg_temp.id('b_in')) AND action = 'DELETE'));
END $b$);

SELECT pg_temp.expect('X-13d: a one-day row on the lock''s first or last day can''t be deleted', $b$
BEGIN
  INSERT INTO rotations (id, user_id, start_date, end_date, rotation_type, crew_member, is_projected) VALUES
    (pg_temp.id('d_first'), pg_temp.id('a'), pg_temp.d(10), pg_temp.d(10), 'off', 'crew_a', false),
    (pg_temp.id('d_last'), pg_temp.id('a'), pg_temp.d(20), pg_temp.d(20), 'off', 'crew_a', false),
    (pg_temp.id('d_before'), pg_temp.id('a'), pg_temp.d(9), pg_temp.d(9), 'off', 'crew_a', false),
    (pg_temp.id('d_after'), pg_temp.id('a'), pg_temp.d(21), pg_temp.d(21), 'off', 'crew_a', false),
    (pg_temp.id('d_proj'), pg_temp.id('a'), pg_temp.d(8), pg_temp.d(10), 'off', 'crew_a', true);
  PERFORM pg_temp.as_user('a');
  DELETE FROM rotations WHERE id IN (pg_temp.id('d_first'), pg_temp.id('d_last'));
  PERFORM pg_temp.as_admin();
  PERFORM pg_temp.ok('a row on the lock''s first or last day was deleted',
    pg_temp.rot('d_first') IS NOT NULL AND pg_temp.rot('d_last') IS NOT NULL);
  PERFORM pg_temp.as_user('a');
  DELETE FROM rotations WHERE id IN (pg_temp.id('d_before'), pg_temp.id('d_after'), pg_temp.id('d_proj'));
  PERFORM pg_temp.as_admin();
  PERFORM pg_temp.ok('a day just outside the lock, or a projection ending on its first day, wasn''t deleted',
    pg_temp.rot('d_before') IS NULL AND pg_temp.rot('d_after') IS NULL AND pg_temp.rot('d_proj') IS NULL);
END $b$);

-- A direct delete or update holds the rotation row before its triggers run, and Reset All
-- holds the profile before the rows. So the guards must not wait on the profile there, or a
-- delete from one device and a Reset All from another could each wait on the other. Checked
-- with the profile row's xmax, which a row hold sets: q's profile hasn't been held before.
SELECT pg_temp.expect('X-13d: a direct delete or update doesn''t hold the owner''s profile', $b$
DECLARE v_lock UUID := gen_random_uuid();
BEGIN
  INSERT INTO auth.users (id, email, encrypted_password, email_confirmed_at, created_at, updated_at, raw_app_meta_data, raw_user_meta_data, aud, role)
  VALUES (pg_temp.id('q'), 'x13-q-test@example.com', 'x', now(), now(), now(), '{}', '{}', 'authenticated', 'authenticated');
  INSERT INTO profiles (id) VALUES (pg_temp.id('q')) ON CONFLICT (id) DO NOTHING;
  INSERT INTO agreed_locks (group_id, user_id, start_date, end_date, locked_by)
  VALUES (v_lock, pg_temp.id('q'), pg_temp.d(10), pg_temp.d(20), pg_temp.id('q'));
  INSERT INTO rotations (id, user_id, start_date, end_date, rotation_type, crew_member, is_projected) VALUES
    (pg_temp.id('q_in'), pg_temp.id('q'), pg_temp.d(12), pg_temp.d(14), 'off', 'crew_a', false),
    (pg_temp.id('q_out'), pg_temp.id('q'), pg_temp.d(40), pg_temp.d(42), 'off', 'crew_a', false);
  PERFORM pg_temp.ok('q''s profile was already held',
    (SELECT xmax::text = '0' FROM profiles WHERE id = pg_temp.id('q')));
  PERFORM pg_temp.as_user('q');
  DELETE FROM rotations WHERE id IN (pg_temp.id('q_in'), pg_temp.id('q_out'));
  PERFORM pg_temp.as_admin();
  PERFORM pg_temp.ok('the delete didn''t keep the locked row and delete the other',
    pg_temp.rot('q_in') IS NOT NULL AND pg_temp.rot('q_out') IS NULL);
  PERFORM pg_temp.ok('a direct delete held the owner''s profile',
    (SELECT xmax::text = '0' FROM profiles WHERE id = pg_temp.id('q')));
  PERFORM pg_temp.as_user('q');
  UPDATE rotations SET rotation_type = 'onboard' WHERE id = pg_temp.id('q_in');
  PERFORM pg_temp.as_admin();
  PERFORM pg_temp.ok('the update changed the locked row', pg_temp.rot('q_in')->>'rotation_type' = 'off');
  PERFORM pg_temp.ok('a direct update held the owner''s profile',
    (SELECT xmax::text = '0' FROM profiles WHERE id = pg_temp.id('q')));
END $b$);

-- Signed in as s while deleting: the audit log needs an actor for the rows it deletes, as for
-- any account with rotations. This checks that the delete trigger doesn't stop the cascade.
SELECT pg_temp.expect('X-13d: deleting an account still removes its locked rows and locks', $b$
DECLARE v TEXT;
BEGIN
  PERFORM pg_temp.ok('s''s row wasn''t saved', pg_temp.add('s', 's_row', 's', 10, 12));
  PERFORM pg_temp.lock('s', 1, 20);
  PERFORM pg_temp.ok('s''s lock isn''t one row', (SELECT count(*) FROM agreed_locks WHERE locked_by = pg_temp.id('s')) = 1);
  v := pg_temp.try(format('DELETE FROM auth.users WHERE id = %L', pg_temp.id('s')));
  PERFORM pg_temp.ok('deleting s''s account got ' || v, v = 'ok');
  PERFORM pg_temp.ok('s''s row or lock is still there',
    pg_temp.rot('s_row') IS NULL AND NOT EXISTS (SELECT 1 FROM agreed_locks WHERE user_id = pg_temp.id('s')));
END $b$);

-- ── e: Reset All ────────────────────────────────────────────────────────────
SELECT pg_temp.expect('X-13e: Reset All keeps confirmed rows on locked days, dated at the clear', $b$
DECLARE v_at TIMESTAMPTZ; v_audit BIGINT;
BEGIN
  PERFORM pg_temp.triggers(false);
  UPDATE rotations SET updated_at = now() - interval '1 day' WHERE user_id = pg_temp.id('a');
  PERFORM pg_temp.triggers(true);
  SELECT count(*) INTO v_audit FROM rotation_audit WHERE rotation_id IN (pg_temp.id('a_in'), pg_temp.id('a_span'));
  PERFORM pg_temp.as_user('a');
  v_at := public.clear_my_rotations(false);
  PERFORM pg_temp.as_admin();
  PERFORM pg_temp.ok('Reset All didn''t keep exactly the locked rows and the projection',
    (SELECT array_agg(id ORDER BY id) FROM rotations WHERE user_id = pg_temp.id('a'))
      = (SELECT array_agg(u ORDER BY u) FROM unnest(ARRAY[pg_temp.id('a_in'), pg_temp.id('a_span'), pg_temp.id('a_proj')]) u));
  PERFORM pg_temp.ok('a kept row isn''t dated at or after the clear',
    (SELECT bool_and(updated_at >= v_at) FROM rotations WHERE id IN (pg_temp.id('a_in'), pg_temp.id('a_span'))));
  PERFORM pg_temp.ok('dating the kept rows was written to the audit log',
    (SELECT count(*) FROM rotation_audit WHERE rotation_id IN (pg_temp.id('a_in'), pg_temp.id('a_span'))) = v_audit);
  PERFORM pg_temp.as_user('a');
  PERFORM public.clear_my_rotations(true);
  PERFORM pg_temp.as_admin();
  PERFORM pg_temp.ok('clearing projections kept the one on locked days', pg_temp.rot('a_proj') IS NULL);
  PERFORM pg_temp.as_user('b');
  PERFORM public.unlock_agreed_range(pg_temp.grp('a', 10));
  PERFORM public.clear_my_rotations(false);
  PERFORM pg_temp.as_admin();
  PERFORM pg_temp.ok('after unlocking, Reset All kept b''s row', pg_temp.rot('b_in') IS NULL);
END $b$);

-- a_mgr is a day m scheduled, kept because a is managed crew, on days of an unlocked lock
SELECT pg_temp.expect('X-13e: Reset All dates only the confirmed rows it kept for an active lock', $b$
BEGIN
  INSERT INTO rotations (id, user_id, start_date, end_date, rotation_type, crew_member, created_via)
  VALUES (pg_temp.id('a_mgr'), pg_temp.id('a'), pg_temp.d(61), pg_temp.d(62), 'onboard', 'crew_a', 'manager');
  PERFORM pg_temp.lock('a', 60, 65);
  PERFORM pg_temp.as_user('a');
  PERFORM public.unlock_agreed_range(pg_temp.grp('a', 60));
  PERFORM pg_temp.as_admin();
  PERFORM pg_temp.triggers(false);
  UPDATE rotations SET updated_at = now() - interval '1 day' WHERE user_id = pg_temp.id('a');
  PERFORM pg_temp.triggers(true);
  PERFORM pg_temp.as_user('a');
  PERFORM public.clear_my_rotations(false);
  PERFORM pg_temp.as_admin();
  PERFORM pg_temp.ok('a locked row wasn''t dated now', (pg_temp.rot('a_in')->>'updated_at')::timestamptz = now());
  PERFORM pg_temp.ok('a projection on locked days was dated',
    (pg_temp.rot('a_proj')->>'updated_at')::timestamptz = now() - interval '1 day');
  PERFORM pg_temp.ok('a row kept for the manager on unlocked days was dated or deleted',
    (pg_temp.rot('a_mgr')->>'updated_at')::timestamptz = now() - interval '1 day');
END $b$);

SELECT pg_temp.expect('X-13e: Reset All never dates a kept row back before a later clear', $b$
DECLARE v_at TIMESTAMPTZ;
BEGIN
  -- Another device's Reset All started later and saved its time first. a_in was changed
  -- after that, but less than an hour from now, so only the saved time keeps it.
  PERFORM pg_temp.triggers(false);
  UPDATE profiles SET rotations_cleared_at = now() + interval '30 minutes' WHERE id = pg_temp.id('a');
  UPDATE rotations SET updated_at = now() + interval '45 minutes' WHERE id = pg_temp.id('a_in');
  UPDATE rotations SET updated_at = now() - interval '1 day' WHERE id = pg_temp.id('a_span');
  PERFORM pg_temp.triggers(true);
  PERFORM pg_temp.as_user('a');
  v_at := public.clear_my_rotations(false);
  PERFORM pg_temp.as_admin();
  PERFORM pg_temp.ok('the clear time moved back', v_at = now() + interval '30 minutes');
  PERFORM pg_temp.ok('a kept row dated after the clear was moved back',
    (pg_temp.rot('a_in')->>'updated_at')::timestamptz = now() + interval '45 minutes');
  PERFORM pg_temp.ok('a kept row dated before it wasn''t dated now',
    (pg_temp.rot('a_span')->>'updated_at')::timestamptz = now());
END $b$);

-- ── f: unlocking ────────────────────────────────────────────────────────────
SELECT pg_temp.expect('X-13f: either partner unlocks the whole lock, and both see who', $b$
DECLARE v_group UUID := pg_temp.grp('a', 10); v INT;
BEGIN
  PERFORM pg_temp.as_user('c');
  PERFORM pg_temp.ok('someone else unlocked it', pg_temp.n(format('SELECT * FROM unlock_agreed_range(%L)', v_group)) = 0);
  PERFORM pg_temp.as_user('m');
  PERFORM pg_temp.ok('a''s manager unlocked it', pg_temp.n(format('SELECT * FROM unlock_agreed_range(%L)', v_group)) = 0);
  PERFORM pg_temp.as_user('a');
  PERFORM pg_temp.ok('a made-up lock unlocked something', pg_temp.n(format('SELECT * FROM unlock_agreed_range(%L)', gen_random_uuid())) = 0);
  PERFORM pg_temp.as_anon();
  PERFORM pg_temp.ok('anon could unlock', pg_temp.try(format('SELECT unlock_agreed_range(%L)', v_group)) LIKE '42501%');
  PERFORM pg_temp.as_admin();
  PERFORM pg_temp.ok('a refused unlock changed the lock', NOT EXISTS (SELECT 1 FROM agreed_locks WHERE unlocked_at IS NOT NULL));

  PERFORM pg_temp.as_user('b');
  PERFORM pg_temp.ok('b''s unlock didn''t return both rows', pg_temp.n(format('SELECT * FROM unlock_agreed_range(%L)', v_group)) = 2);
  PERFORM pg_temp.ok('unlocking again returned rows', pg_temp.n(format('SELECT * FROM unlock_agreed_range(%L)', v_group)) = 0);
  PERFORM pg_temp.as_user('a');
  PERFORM pg_temp.ok('a doesn''t see that b unlocked it',
    pg_temp.n(format('SELECT 1 FROM agreed_locks WHERE unlocked_by = %L AND unlocked_at = now() AND updated_at = now()', pg_temp.id('b'))) = 2);
  PERFORM pg_temp.ok('a still has ranges', pg_temp.n(format('SELECT 1 FROM agreed_lock_ranges(%L)', pg_temp.id('a'))) = 0);
  PERFORM pg_temp.as_admin();
  PERFORM pg_temp.ok('after unlocking, a row couldn''t be added', pg_temp.add('a', 'n_in', 'a', 15, 16));
  PERFORM pg_temp.ok('after unlocking, a row couldn''t change', NOT pg_temp.kept('a', 'a_in', 'rotation_type = ''onboard'''));
  PERFORM pg_temp.as_user('a');
  DELETE FROM rotations WHERE id = pg_temp.id('a_span');
  PERFORM pg_temp.as_admin();
  PERFORM pg_temp.ok('after unlocking, a row couldn''t be deleted', pg_temp.rot('a_span') IS NULL);
  PERFORM pg_temp.as_user('a');
  PERFORM pg_temp.ok('the same days couldn''t be locked again', pg_temp.n('SELECT * FROM lock_agreed_range(CURRENT_DATE + 10, CURRENT_DATE + 20)') = 2);
END $b$);

-- ── g: not a manager lock ───────────────────────────────────────────────────
SELECT pg_temp.expect('X-13g: managers aren''t stopped by an agreed lock, and don''t see it as theirs', $b$
DECLARE v_save JSONB; v_new UUID; v TEXT;
BEGIN
  PERFORM pg_temp.as_user('a');
  PERFORM pg_temp.ok('a isn''t managed crew', public.is_managed_crew(pg_temp.id('a')));
  PERFORM pg_temp.as_user('m');
  v_new := public.manager_upsert_rotation(pg_temp.id('a'), pg_temp.d(16), pg_temp.d(17), 'onboard', 'crew_a');
  PERFORM public.manager_upsert_rotation(pg_temp.id('a'), pg_temp.d(12), pg_temp.d(13), 'onboard', 'crew_a', pg_temp.id('a_in'));
  PERFORM public.manager_set_rotation_lock(pg_temp.id('a_out'), true);
  PERFORM public.manager_set_rotation_lock(pg_temp.id('a_out'), false);
  v_save := public.manager_apply_rotation_batch(jsonb_build_array(jsonb_build_object('user_id', pg_temp.id('a'),
    'start_date', pg_temp.d(18), 'end_date', pg_temp.d(19), 'rotation_type', 'off', 'crew_member', 'crew_a')),
    ARRAY[pg_temp.id('a_span')]);
  PERFORM pg_temp.as_admin();
  PERFORM pg_temp.ok('a manager''s save, edit or batch on locked days didn''t work',
    pg_temp.rot('a_span') IS NULL AND pg_temp.rot('a_in')->>'end_date' = pg_temp.d(13)::text
    AND EXISTS (SELECT 1 FROM rotations WHERE id = v_new)
    AND EXISTS (SELECT 1 FROM rotations WHERE user_id = pg_temp.id('a') AND start_date = pg_temp.d(18)));
  PERFORM pg_temp.as_user('m');
  PERFORM public.manager_undo_rotation_batch((v_save->>'batch_id')::uuid);
  PERFORM public.manager_delete_rotation(v_new);
  PERFORM pg_temp.as_admin();
  PERFORM pg_temp.ok('a manager''s Undo or delete on locked days didn''t work',
    pg_temp.rot('a_span') IS NOT NULL AND NOT EXISTS (SELECT 1 FROM rotations WHERE id = v_new)
    AND NOT EXISTS (SELECT 1 FROM rotations WHERE user_id = pg_temp.id('a') AND start_date = pg_temp.d(18)));
  PERFORM pg_temp.ok('an agreed lock set the manager''s lock or marked a row as the manager''s',
    (SELECT bool_and(NOT locked AND created_via = 'crew') FROM rotations
      WHERE id IN (pg_temp.id('a_in'), pg_temp.id('a_span'), pg_temp.id('b_in'))));
  PERFORM pg_temp.as_user('m');
  PERFORM pg_temp.ok('the vessel schedule shows a manager''s lock on agreed days',
    (SELECT count(*) = 2 AND NOT bool_or(locked) FROM public.get_vessel_rotations(pg_temp.id('v'), CURRENT_DATE, CURRENT_DATE + 30)
      WHERE rotation_id IN (pg_temp.id('a_in'), pg_temp.id('a_span'))));
END $b$);

SELECT pg_temp.expect('X-13g: while manager access is off, an agreed row is cut at the day before the pause', $b$
DECLARE v_end DATE;
BEGIN
  PERFORM pg_temp.as_user('a');
  PERFORM pg_temp.as_admin();
  INSERT INTO rotations (id, user_id, start_date, end_date, rotation_type, crew_member)
  VALUES (pg_temp.id('a_hist'), pg_temp.id('a'), pg_temp.d(-10), pg_temp.d(12), 'onboard', 'crew_a');
  UPDATE rotation_audit SET created_at = now() - interval '20 days' WHERE rotation_id = pg_temp.id('a_hist');
  PERFORM pg_temp.as_user('a');
  PERFORM public.set_manager_access(pg_temp.id('org'), false);
  PERFORM public.clear_my_rotations(false);
  PERFORM pg_temp.as_user('m');
  SELECT end_date INTO v_end FROM public.get_vessel_rotations(pg_temp.id('v'), CURRENT_DATE - 30, CURRENT_DATE + 30)
   WHERE rotation_id = pg_temp.id('a_hist');
  PERFORM pg_temp.as_admin();
  PERFORM pg_temp.ok('Reset All deleted the agreed row', pg_temp.rot('a_hist') IS NOT NULL);
  PERFORM pg_temp.ok('the paused manager doesn''t see the agreed row cut at the day before: ' || COALESCE(v_end::text, 'hidden'),
    v_end = (now() AT TIME ZONE 'UTC')::date - 1);
END $b$);

-- ── h: unlinking, and people with no partner ────────────────────────────────
SELECT pg_temp.expect('X-13h: someone with no partner locks and unlocks their own days', $b$
DECLARE v_group UUID;
BEGIN
  PERFORM pg_temp.ok('s''s row wasn''t saved', pg_temp.add('s', 's_row', 's', 30, 32));
  PERFORM pg_temp.ok('s''s lock isn''t one row', (SELECT count(*) FROM pg_temp.lock('s', 30, 40)) = 1);
  v_group := pg_temp.grp('s', 30);
  PERFORM pg_temp.ok('s''s lock isn''t locked by s',
    (SELECT locked_by FROM agreed_locks WHERE group_id = v_group) = pg_temp.id('s'));
  PERFORM pg_temp.ok('s could add a row on their locked days', NOT pg_temp.add('s', 's_in', 's', 35, 35));
  PERFORM pg_temp.ok('s could change their locked row', pg_temp.kept('s', 's_row', 'rotation_type = ''onboard'''));
  PERFORM pg_temp.ok('a''s lock stops s', pg_temp.add('s', 's_other', 's', 15, 15));
  PERFORM pg_temp.as_user('a');
  PERFORM pg_temp.ok('a could see s''s lock', pg_temp.n('SELECT 1 FROM agreed_locks') = 2);
  PERFORM pg_temp.as_user('s');
  PERFORM pg_temp.ok('s couldn''t unlock', pg_temp.n(format('SELECT * FROM unlock_agreed_range(%L)', v_group)) = 1);
  PERFORM pg_temp.as_admin();
  PERFORM pg_temp.ok('s still can''t add a row', pg_temp.add('s', 's_in', 's', 35, 35));
END $b$);

-- The guard checks the ranges of the row's owner, not of the person writing
SELECT pg_temp.expect('X-13h: a lock on one partner''s days only stops writes to that person''s days', $b$
BEGIN
  PERFORM pg_temp.ok('s''s row wasn''t saved', pg_temp.add('s', 's_row', 's', 33, 34));
  PERFORM pg_temp.ok('s''s lock isn''t one row', (SELECT count(*) FROM pg_temp.lock('s', 30, 40)) = 1);
  INSERT INTO partnerships (inviter_id, invitee_id, status) VALUES (pg_temp.id('s'), pg_temp.id('c'), 'accepted');
  PERFORM pg_temp.ok('c''s row for s outside the lock wasn''t saved', pg_temp.add('c', 's_free', 's', 50, 50));
  PERFORM pg_temp.ok('c''s row for s on s''s locked days was saved', NOT pg_temp.add('c', 's_by_c', 's', 35, 35));
  PERFORM pg_temp.ok('c''s change to s''s locked row was saved', pg_temp.kept('c', 's_row', 'rotation_type = ''onboard'''));
  PERFORM pg_temp.ok('c couldn''t add their own row on those days', pg_temp.add('c', 'c_own', 'c', 35, 35));
  PERFORM pg_temp.ok('c couldn''t change their own row on those days', NOT pg_temp.kept('c', 'c_own', 'rotation_type = ''onboard'''));
  PERFORM pg_temp.ok('s couldn''t add a row for c on those days', pg_temp.add('s', 's_for_c', 'c', 36, 36));
  PERFORM pg_temp.ok('s couldn''t change c''s row on those days', NOT pg_temp.kept('s', 'c_own', 'rotation_type = ''off'''));
END $b$);

SELECT pg_temp.expect('X-13h: after unlinking, each keeps their half; a new partner sees and can unlock it', $b$
DECLARE v_group UUID := pg_temp.grp('a', 10); v_group2 UUID; v TEXT;
BEGIN
  -- b also locks days 50..55 for both, then a unlinks
  PERFORM pg_temp.lock('b', 50, 55);
  v_group2 := pg_temp.grp('a', 50);
  PERFORM pg_temp.as_user('a');
  PERFORM public.dissolve_partnership();
  PERFORM pg_temp.ok('a still reads b''s rows', pg_temp.n('SELECT 1 FROM agreed_locks') = 2);
  PERFORM pg_temp.as_admin();
  PERFORM pg_temp.ok('unlinking changed a lock', NOT EXISTS (SELECT 1 FROM agreed_locks WHERE unlocked_at IS NOT NULL));
  PERFORM pg_temp.ok('after unlinking, a''s half stopped working', NOT pg_temp.add('a', 'n_in', 'a', 15, 15));
  PERFORM pg_temp.ok('after unlinking, b''s half stopped working', pg_temp.kept('b', 'b_in', 'rotation_type = ''off'''));
  PERFORM pg_temp.as_user('a');
  PERFORM pg_temp.ok('a''s unlock didn''t unlock only a''s half', pg_temp.n(format('SELECT * FROM unlock_agreed_range(%L)', v_group)) = 1);
  PERFORM pg_temp.as_admin();
  PERFORM pg_temp.ok('b''s half was unlocked by a',
    (SELECT unlocked_at IS NULL FROM agreed_locks WHERE group_id = v_group AND user_id = pg_temp.id('b')));
  PERFORM pg_temp.ok('after a unlocked, a still can''t add a row', pg_temp.add('a', 'n_in', 'a', 15, 15));

  -- a links with c: c sees a's half of b's lock, and can unlock it
  INSERT INTO partnerships (inviter_id, invitee_id, status) VALUES (pg_temp.id('c'), pg_temp.id('a'), 'accepted');
  PERFORM pg_temp.as_user('c');
  PERFORM pg_temp.ok('c doesn''t see a''s rows, with b as the locker',
    pg_temp.n(format('SELECT 1 FROM agreed_locks WHERE user_id = %L', pg_temp.id('a'))) = 2
    AND pg_temp.n(format('SELECT 1 FROM agreed_locks WHERE locked_by = %L AND group_id = %L', pg_temp.id('b'), v_group2)) = 1
    AND pg_temp.n(format('SELECT 1 FROM agreed_locks WHERE user_id = %L', pg_temp.id('b'))) = 0);
  v := pg_temp.try('SELECT public.lock_agreed_range(CURRENT_DATE + 52, CURRENT_DATE + 60)');
  PERFORM pg_temp.ok('c''s lock over a''s locked days got ' || v, v LIKE 'RT409%');
  PERFORM pg_temp.ok('c couldn''t unlock a''s half', pg_temp.n(format('SELECT * FROM unlock_agreed_range(%L)', v_group2)) = 1);
  PERFORM pg_temp.as_admin();
  PERFORM pg_temp.ok('c''s unlock changed b''s half or wasn''t marked as c''s',
    (SELECT unlocked_at IS NULL FROM agreed_locks WHERE group_id = v_group2 AND user_id = pg_temp.id('b'))
    AND (SELECT unlocked_by = pg_temp.id('c') FROM agreed_locks WHERE group_id = v_group2 AND user_id = pg_temp.id('a')));
  PERFORM pg_temp.ok('a new lock with c isn''t for a and c',
    (SELECT array_agg(user_id ORDER BY user_id) FROM pg_temp.lock('c', 52, 60))
      = (SELECT array_agg(u ORDER BY u) FROM unnest(ARRAY[pg_temp.id('a'), pg_temp.id('c')]) u));
END $b$);

DO $$
BEGIN
  IF EXISTS (SELECT 1 FROM x13_failed) THEN
    RAISE EXCEPTION 'X-13 FIXTURE FAILED:%', (SELECT string_agg(E'\n  - ' || label || ': ' || detail, '' ORDER BY ord) FROM x13_failed);
  END IF;
END $$;
ROLLBACK;
SELECT 'X13_OK';
SQL

# ---------------------------------------------------------------------------
# SEC-01 Assertion: No SECURITY DEFINER function may be anon-executable
#
# Guards against the regression class where CREATE OR REPLACE FUNCTION in a
# later migration re-acquires the default PUBLIC EXECUTE grant (this happened
# with migrations 011/012 after the 2026-05-14 revoke).
#
# Allowed exceptions (documented in 014_function_grants_and_guards.sql):
#   - get_partner_id()          — RLS policy helper on rotations/profiles quals;
#   - is_manager_of_user(uuid)  — evaluated during anon share-link reads.
# These two are caller-scoped predicates returning NULL/false for anon.
#   - get_shared_calendar(text) — the share page; needs the exact token (023).
# ---------------------------------------------------------------------------
echo "==> Running SEC-01 assertion (no anon-executable SECURITY DEFINER functions)..."

SEC01_RESULT=$(psql "$LOCAL_DB_URL" --tuples-only --no-align <<'SQL'
SELECT CASE WHEN count(*) = 0 THEN 'SEC01_OK'
       ELSE 'SEC01_FAIL: ' || string_agg(p.proname || ' (' || pr.grantee || ')', ', ')
       END
FROM pg_proc p
JOIN pg_namespace n ON n.oid = p.pronamespace
JOIN information_schema.routine_privileges pr
  ON pr.routine_schema = 'public' AND pr.routine_name = p.proname
  AND pr.privilege_type = 'EXECUTE'
WHERE n.nspname = 'public'
  AND p.prosecdef
  AND (
    pr.grantee = 'PUBLIC'
    OR (pr.grantee = 'anon' AND p.oid::regprocedure::text NOT IN (
      'get_partner_id()', 'is_manager_of_user(uuid)', 'get_shared_calendar(text)'))
  );
SQL
) || SEC01_RESULT="psql failed: $SEC01_RESULT"

if [[ "$SEC01_RESULT" == "SEC01_OK" ]]; then
  echo "==> SEC-01 assertion: PASSED (no unexpected PUBLIC/anon EXECUTE on SECURITY DEFINER functions)"
else
  echo "==> SEC-01 assertion: FAILED"
  echo "$SEC01_RESULT"
  FAILED+=("SEC-01")
fi

if [[ ${#FAILED[@]} -gt 0 ]]; then
  echo ""
  echo "==> migration-replay.sh FAILED: ${FAILED[*]} (every check was run)"
  exit 1
fi

echo ""
echo "==> migration-replay.sh complete. All migrations applied; P-02, P-04, X-01 to X-13, R9-6 and SEC-01 checks passed."
