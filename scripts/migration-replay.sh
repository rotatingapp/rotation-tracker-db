#!/usr/bin/env bash
# migration-replay.sh
#
# Applies all migrations to a local Supabase instance and runs fixture
# assertions P-02, P-04 and X-01 to X-04, plus the SEC-01 grant check. Once the
# migrations apply, every check runs even if one fails. Any failure still makes
# the script exit with an error.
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
echo "==> Applying migrations..."
for migration in "$REPO_ROOT"/migrations/*.sql; do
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
# P-04 Fixture: Manager INSERT with own user_id must be rejected by RLS
#
# Setup: Create a manager user with an active crew_assignment for themselves
#        (which is an unusual but valid scenario that must be blocked).
#        Simulate the manager's auth context using SET LOCAL.
# Assert: INSERT INTO rotations with user_id = manager's auth.uid() is rejected
#         by the RLS WITH CHECK (NEW.user_id != (SELECT auth.uid()) guard).
# ---------------------------------------------------------------------------
echo "==> Running P-04 fixture (manager self-write must be rejected)..."

run_fixture "P-04" P04_OK "manager self-write correctly blocked" <<'SQL'
DO $$
DECLARE
  v_manager_id  UUID := gen_random_uuid();
  v_crew_id     UUID := gen_random_uuid();
  v_org_id      UUID;
  v_vessel_id   UUID;
  v_position_id UUID;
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

  -- Also assign the manager themselves (makes is_manager_of_user(v_manager_id) potentially true)
  -- This is the P-04 attack vector: manager tries to write their own rotation
  INSERT INTO crew_assignments (position_id, user_id, start_date)
  VALUES (v_position_id, v_manager_id, CURRENT_DATE - 10);

  -- Set auth context as the manager
  PERFORM set_config('request.jwt.claims', json_build_object('sub', v_manager_id::text)::text, true);
  PERFORM set_config('role', 'authenticated', true);

  -- Attempt to INSERT a rotation for the manager themselves (self-write — P-04 attack)
  -- This should be REJECTED by the RLS WITH CHECK: NEW.user_id != (SELECT auth.uid())
  BEGIN
    INSERT INTO rotations (user_id, start_date, end_date, rotation_type, crew_member, created_via)
    VALUES (v_manager_id, CURRENT_DATE, CURRENT_DATE + 14, 'onboard', 'crew_a', 'manager');

    -- If we reach here, the INSERT was NOT rejected — P-04 fixture fails
    v_insert_ok := true;
  EXCEPTION
    WHEN insufficient_privilege THEN
      -- Expected: RLS correctly blocked the self-write (SQLSTATE 42501)
      v_insert_ok := false;
      -- Any other error (e.g. a constraint) fails the fixture: RLS wasn't what blocked it
  END;

  -- Clean up as superuser: RLS would block or hide these rows for the manager
  PERFORM set_config('role', 'postgres', true);
  DELETE FROM rotations WHERE user_id = v_manager_id AND created_via = 'manager';
  DELETE FROM crew_assignments WHERE position_id = v_position_id;
  DELETE FROM crew_positions WHERE id = v_position_id;
  DELETE FROM vessels WHERE id = v_vessel_id;
  DELETE FROM org_memberships WHERE org_id = v_org_id;
  DELETE FROM organizations WHERE id = v_org_id;
  DELETE FROM auth.users WHERE id IN (v_manager_id, v_crew_id);

  IF v_insert_ok THEN
    RAISE EXCEPTION 'P-04 FIXTURE FAILED: RLS allowed manager to INSERT rotation with own user_id. The NEW.user_id != (SELECT auth.uid()) guard is missing or incorrect in the manager INSERT policy.';
  END IF;

  RAISE NOTICE 'P-04 PASSED: RLS correctly blocked manager self-write';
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

  -- Manager context: write a rotation FOR the crew member. This exercises the
  -- real INSERT policy arm: is_manager_of_user(user_id) AND user_id <> auth.uid()
  -- AND created_via = 'manager'.
  PERFORM set_config('request.jwt.claims', json_build_object('sub', v_manager_id::text)::text, true);
  PERFORM set_config('role', 'authenticated', true);
  INSERT INTO rotations (user_id, start_date, end_date, rotation_type, crew_member, created_via)
  VALUES (v_crew_id, CURRENT_DATE, CURRENT_DATE + 14, 'onboard', 'crew_a', 'manager');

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
echo "==> migration-replay.sh complete. All migrations applied; P-02, P-04, X-01, X-02, X-03, X-04 and SEC-01 checks passed."
