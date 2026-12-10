-- 035: agreed locks. A person, or both people in a partner link, can lock a date range of
-- their confirmed days.
--
-- lock_agreed_range(start, end) locks the range for the caller and, if they have one, their
-- partner: one agreed_locks row each, sharing a group_id. Either of them unlocks the whole
-- lock with unlock_agreed_range(group_id). Unlocked rows stay, marked with who unlocked them
-- and when, so the other person's app can say so. A lock covers every day in the range,
-- empty days included, and is at most 366 days. Overlapping active locks of the same people
-- are refused (RT409). Past dates are allowed.
--
-- Only those two functions write agreed_locks. The person and their partner can read it,
-- and anon gets an error (not an empty list). After a partner link ends, each person keeps
-- their own row and can still unlock it, and a later partner can read and unlock it too.
--
-- While a range is locked for someone, direct writes to their rotations (the crew app and
-- partners) can't add, change, delete or clear confirmed days in it. As 031 does for the
-- manager's days, a write that breaks the rule keeps the server's copy (dated now, so the
-- device downloads it again) or is skipped, rather than raising:
--   - A new confirmed row that overlaps the range isn't saved.
--   - A change keeps the server's copy if it would change which days of the row are in the
--     range, or any other field of a row with days in it. Days outside the range can change.
--   - A delete of a confirmed row that overlaps the range affects no rows.
--   - clear_my_rotations (Reset All) keeps those rows, and dates any it kept that were last
--     changed before the clear time it returns, so devices don't drop them.
-- Projections are never locked. It's a separate marker from rotations.locked: it never sets
-- that column or created_via, is_managed_crew ignores it, managers can't read agreed_locks,
-- and the manager functions (which run as the owner) aren't stopped by it.
--
-- New: table agreed_locks (with an index, a select policy and the realtime publication),
-- functions agreed_lock_ranges(uuid), lock_agreed_range(date, date),
-- unlock_agreed_range(uuid) and guard_direct_rotation_delete(), trigger
-- rotations_guard_direct_delete.
-- Replaced (CREATE OR REPLACE keeps their grants and triggers): guard_direct_rotation_write()
-- and clear_my_rotations(boolean), each the same as 032 plus the rules above.
-- Not changed: is_managed_crew, the rotations policies, the manager functions, Undo,
-- get_vessel_rotations, get_shared_calendar and anything in 034.
--
-- Needs 034. Run as one transaction. Adding the delete trigger briefly locks rotations: if
-- it times out, nothing has changed, so run it again.
DO $$
BEGIN
  IF to_regprocedure('public.set_manager_access(uuid,boolean)') IS NULL THEN
    RAISE EXCEPTION '035 needs 034: apply that first';
  END IF;
END;
$$;

SET LOCAL lock_timeout = '800ms';

-- ── 1. The locks ────────────────────────────────────────────────────────────
CREATE TABLE public.agreed_locks (
  id          uuid PRIMARY KEY DEFAULT gen_random_uuid(),
  group_id    uuid NOT NULL,
  user_id     uuid NOT NULL REFERENCES auth.users(id) ON DELETE CASCADE,
  start_date  date NOT NULL,
  end_date    date NOT NULL,
  locked_by   uuid REFERENCES auth.users(id) ON DELETE SET NULL,
  locked_at   timestamptz NOT NULL DEFAULT now(),
  unlocked_by uuid REFERENCES auth.users(id) ON DELETE SET NULL,
  unlocked_at timestamptz,
  updated_at  timestamptz NOT NULL DEFAULT now(),
  CONSTRAINT agreed_locks_dates CHECK (end_date >= start_date AND end_date - start_date < 366),
  CONSTRAINT agreed_locks_unlocked_at CHECK (unlocked_by IS NULL OR unlocked_at IS NOT NULL),
  CONSTRAINT agreed_locks_one_per_person UNIQUE (group_id, user_id)
);

CREATE INDEX agreed_locks_active ON public.agreed_locks (user_id, start_date) WHERE unlocked_at IS NULL;

ALTER TABLE public.agreed_locks ENABLE ROW LEVEL SECURITY;
REVOKE ALL ON public.agreed_locks FROM PUBLIC, anon, authenticated;
GRANT SELECT ON public.agreed_locks TO authenticated;
GRANT ALL ON public.agreed_locks TO service_role;

CREATE POLICY "People and partners can view agreed locks" ON public.agreed_locks
  FOR SELECT TO authenticated
  USING ((user_id = (SELECT auth.uid())) OR (user_id = (SELECT public.get_partner_id())));

-- The person's active ranges, for the caller or the caller's partner (nothing for anyone
-- else). It doesn't hold the profile: a direct delete or update holds the rotation row
-- before the guards run, and Reset All holds the profile before the rows, so a hold here
-- could leave a delete on one device and a Reset All on another each waiting on the other.
-- A new row or an upload already holds the profile (rotation_clear_time), so a lock waits
-- for it or it waits for the lock. A direct delete or update that races a new lock is the
-- same as one made just before the lock.
CREATE FUNCTION public.agreed_lock_ranges(p_user_id uuid)
RETURNS TABLE(start_date date, end_date date)
LANGUAGE plpgsql
VOLATILE
SECURITY DEFINER
SET search_path = ''
AS $$
BEGIN
  IF p_user_id IS NULL
     OR (p_user_id IS DISTINCT FROM (SELECT auth.uid())
         AND p_user_id IS DISTINCT FROM (SELECT public.get_partner_id())) THEN
    RETURN;
  END IF;
  RETURN QUERY
  SELECT l.start_date, l.end_date FROM public.agreed_locks l
   WHERE l.user_id = p_user_id AND l.unlocked_at IS NULL;
END;
$$;

-- authenticated: the guards below run as the caller and call it
REVOKE ALL ON FUNCTION public.agreed_lock_ranges(uuid) FROM PUBLIC, anon, authenticated, service_role;
GRANT EXECUTE ON FUNCTION public.agreed_lock_ranges(uuid) TO authenticated, service_role;

-- ── 2. Locking and unlocking ────────────────────────────────────────────────
-- Locks the range for the caller and their partner. Returns the new rows.
CREATE FUNCTION public.lock_agreed_range(p_start_date date, p_end_date date)
RETURNS SETOF public.agreed_locks
LANGUAGE plpgsql
VOLATILE
SECURITY DEFINER
SET search_path = ''
AS $$
DECLARE
  v_me      uuid := (SELECT auth.uid());
  v_partner uuid;
  v_group   uuid := gen_random_uuid();
  v_clash   record;
BEGIN
  IF v_me IS NULL THEN
    RAISE EXCEPTION 'Not allowed' USING ERRCODE = '42501';
  END IF;
  IF p_start_date IS NULL OR p_end_date IS NULL OR p_end_date < p_start_date
     OR p_end_date - p_start_date >= 366 THEN
    RAISE EXCEPTION 'Pick a range of up to a year' USING ERRCODE = '22023';
  END IF;

  -- Partner links change under the same lock (022), so the partner can't change mid-way
  v_partner := public.get_partner_id();
  PERFORM public.lock_partner_users(v_me, COALESCE(v_partner, v_me));
  IF public.get_partner_id() IS DISTINCT FROM v_partner THEN
    RAISE EXCEPTION 'Your partner link changed: try again' USING ERRCODE = 'RT409';
  END IF;

  -- Their profiles, in id order: a new row or an upload on either person's days waits for
  -- this to finish (see rotation_clear_time), and so does another lock
  INSERT INTO public.profiles (id) VALUES (v_me) ON CONFLICT (id) DO NOTHING;
  PERFORM 1 FROM public.profiles p WHERE p.id IN (v_me, v_partner) ORDER BY p.id FOR UPDATE;

  SELECT l.start_date, l.end_date INTO v_clash
    FROM public.agreed_locks l
   WHERE l.user_id IN (v_me, v_partner) AND l.unlocked_at IS NULL
     AND l.start_date <= p_end_date AND l.end_date >= p_start_date
   ORDER BY l.start_date
   LIMIT 1;
  IF FOUND THEN
    RAISE EXCEPTION 'Already locked: % to %', v_clash.start_date, v_clash.end_date USING ERRCODE = 'RT409';
  END IF;

  RETURN QUERY
  INSERT INTO public.agreed_locks (group_id, user_id, start_date, end_date, locked_by)
  SELECT v_group, u, p_start_date, p_end_date, v_me
    FROM unnest(ARRAY[v_me, v_partner]) u
   WHERE u IS NOT NULL
  RETURNING *;
END;
$$;

REVOKE ALL ON FUNCTION public.lock_agreed_range(date, date) FROM PUBLIC, anon, authenticated, service_role;
GRANT EXECUTE ON FUNCTION public.lock_agreed_range(date, date) TO authenticated;

-- Unlocks the group's active rows of the caller and their current partner. Returns the rows
-- it unlocked: none, without an error, if there was nothing to unlock. It needs no profile
-- hold: a write that races it can only be refused, never let through.
CREATE FUNCTION public.unlock_agreed_range(p_group_id uuid)
RETURNS SETOF public.agreed_locks
LANGUAGE plpgsql
VOLATILE
SECURITY DEFINER
SET search_path = ''
AS $$
DECLARE
  v_me      uuid := (SELECT auth.uid());
  v_partner uuid;
BEGIN
  IF v_me IS NULL THEN
    RAISE EXCEPTION 'Not allowed' USING ERRCODE = '42501';
  END IF;
  v_partner := public.get_partner_id();
  PERFORM public.lock_partner_users(v_me, COALESCE(v_partner, v_me));
  v_partner := public.get_partner_id();

  RETURN QUERY
  UPDATE public.agreed_locks l
     SET unlocked_by = v_me, unlocked_at = now(), updated_at = now()
   WHERE l.group_id = p_group_id
     AND l.unlocked_at IS NULL
     AND l.user_id IN (v_me, v_partner)
  RETURNING l.*;
END;
$$;

REVOKE ALL ON FUNCTION public.unlock_agreed_range(uuid) FROM PUBLIC, anon, authenticated, service_role;
GRANT EXECUTE ON FUNCTION public.unlock_agreed_range(uuid) TO authenticated;

-- ── 3. Direct writes ────────────────────────────────────────────────────────
-- Same as 032, plus the agreed lock rules. CREATE OR REPLACE keeps the trigger and the
-- function's grants.
CREATE OR REPLACE FUNCTION public.guard_direct_rotation_write()
RETURNS trigger
LANGUAGE plpgsql
VOLATILE
SET search_path = ''
AS $$
DECLARE
  v_cleared timestamptz;
  v_lock    record;
  v_old     daterange;
  v_new     daterange;
BEGIN
  IF current_user NOT IN ('anon', 'authenticated') THEN
    RETURN NEW;
  END IF;

  IF TG_OP = 'INSERT' THEN
    -- The owner's last clear of this type. Read first, so the profile is always held before
    -- any rotation is.
    IF current_user = 'authenticated' THEN
      v_cleared := public.rotation_clear_time(NEW.user_id, NEW.is_projected IS TRUE);
    END IF;
    -- An upload of a row that's already here: ON CONFLICT goes on to the UPDATE rules below.
    -- Hold the row until this write ends, so it can't be deleted in between and saved as a
    -- new row as sent. If it was deleted first, it isn't found and is saved as a new row.
    PERFORM 1 FROM public.rotations r WHERE r.id = NEW.id FOR KEY SHARE;
    IF FOUND THEN
      RETURN NEW;
    END IF;
    -- Made and last changed before that clear, so the clear removed it or it was waiting on
    -- a device then. It isn't saved, and the device drops it at its next download.
    IF (NEW.created_at < v_cleared AND NEW.updated_at < v_cleared) IS TRUE THEN
      RETURN NULL;
    END IF;
    -- A new row marked as the manager's (an old app's piece of a manager's day): while the
    -- person has a manager, it isn't saved, and the device drops it at its next download.
    IF NEW.created_via IS NOT DISTINCT FROM 'manager' AND public.is_managed_crew(NEW.user_id) THEN
      RETURN NULL;
    END IF;
    -- New in 035: a confirmed row on the owner's agreed-locked days isn't saved, and the
    -- device drops it at its next download
    IF current_user = 'authenticated' AND NEW.is_projected IS NOT TRUE AND EXISTS (
         SELECT 1 FROM public.agreed_lock_ranges(NEW.user_id) l
          WHERE l.start_date <= NEW.end_date AND l.end_date >= NEW.start_date) THEN
      RETURN NULL;
    END IF;
    -- Otherwise it's saved as a crew row (an old app's Lock in keeps its days, unlocked)
    NEW.created_via := 'crew';
    NEW.locked := false;
    NEW.requires_ack := false;
    RETURN NEW;
  END IF;

  -- UPDATE of a row the manager holds: keep the server's copy
  IF (OLD.locked IS TRUE OR OLD.created_via IS NOT DISTINCT FROM 'manager')
     AND public.is_managed_crew(OLD.user_id) THEN
    -- Nothing to change: write nothing (no audit row, no realtime event)
    IF (to_jsonb(NEW) - 'updated_at') = (to_jsonb(OLD) - 'updated_at') THEN
      RETURN NULL;
    END IF;
    -- A change: keep the server's copy, with a new updated_at so the device downloads it again
    NEW := OLD;
    NEW.updated_at := now();
    RETURN NEW;
  END IF;

  -- Any other row: everything but these can change
  NEW.id := OLD.id;
  NEW.user_id := OLD.user_id;
  NEW.created_via := OLD.created_via;
  NEW.locked := OLD.locked;
  NEW.requires_ack := OLD.requires_ack;

  -- New in 035: a confirmed row's agreed-locked days stay exactly as they are. Its days
  -- outside the lock can change, but nothing else about a row with days in it. Otherwise
  -- keep the server's copy, dated now so the device downloads it again. Projections are
  -- never locked.
  IF current_user = 'authenticated'
     AND (OLD.is_projected IS NOT TRUE OR NEW.is_projected IS NOT TRUE) THEN
    FOR v_lock IN SELECT * FROM public.agreed_lock_ranges(OLD.user_id) LOOP
      v_old := CASE WHEN OLD.is_projected IS NOT TRUE
                    THEN daterange(OLD.start_date, OLD.end_date, '[]') * daterange(v_lock.start_date, v_lock.end_date, '[]')
                    ELSE 'empty'::daterange END;
      v_new := CASE WHEN NEW.is_projected IS NOT TRUE
                    THEN daterange(NEW.start_date, NEW.end_date, '[]') * daterange(v_lock.start_date, v_lock.end_date, '[]')
                    ELSE 'empty'::daterange END;
      IF v_old <> v_new
         OR (NOT isempty(v_old)
             AND (to_jsonb(NEW) - ARRAY['start_date', 'end_date', 'updated_at'])
                 <> (to_jsonb(OLD) - ARRAY['start_date', 'end_date', 'updated_at'])) THEN
        NEW := OLD;
        NEW.updated_at := now();
        RETURN NEW;
      END IF;
    END LOOP;
  END IF;
  RETURN NEW;
END;
$$;

-- Deletes: a confirmed row on the owner's agreed-locked days isn't deleted, and the device
-- gets it back at its next download. Only direct deletes: the manager functions, Reset All
-- and an account deletion's cascade run as the owner. SECURITY INVOKER on purpose, as the
-- guard above: current_user must be the role making the request.
CREATE FUNCTION public.guard_direct_rotation_delete()
RETURNS trigger
LANGUAGE plpgsql
VOLATILE
SET search_path = ''
AS $$
BEGIN
  IF current_user = 'authenticated' AND OLD.is_projected IS NOT TRUE AND EXISTS (
       SELECT 1 FROM public.agreed_lock_ranges(OLD.user_id) l
        WHERE l.start_date <= OLD.end_date AND l.end_date >= OLD.start_date) THEN
    RETURN NULL;
  END IF;
  RETURN OLD;
END;
$$;

REVOKE ALL ON FUNCTION public.guard_direct_rotation_delete() FROM PUBLIC, anon, authenticated, service_role;

CREATE TRIGGER rotations_guard_direct_delete
  BEFORE DELETE ON public.rotations
  FOR EACH ROW EXECUTE FUNCTION public.guard_direct_rotation_delete();

-- ── 4. Reset All ────────────────────────────────────────────────────────────
-- Same as 032, except that it keeps confirmed rows on the caller's agreed-locked days, and
-- dates them now if they were last changed before the clear time it returns, so devices
-- don't drop them as cleared. It never dates a row back: a later clear from another device
-- may already have saved a later time. Dating only moves updated_at, so the audit log skips
-- it. Returns the time saved, which never moves back.
CREATE OR REPLACE FUNCTION public.clear_my_rotations(p_projected boolean)
RETURNS timestamptz
LANGUAGE plpgsql
VOLATILE
SECURITY DEFINER
SET search_path = ''
AS $$
DECLARE
  v_user uuid := (SELECT auth.uid());
  v_at   timestamptz;
BEGIN
  IF v_user IS NULL OR p_projected IS NULL THEN
    RAISE EXCEPTION 'Not allowed' USING ERRCODE = '42501';
  END IF;

  -- The profile first: a direct write of a new row waits for this to finish (see
  -- rotation_clear_time), so it can't be saved between the delete and the time. A lock
  -- waits too, so the rows kept below are the ones locked now.
  INSERT INTO public.profiles (id) VALUES (v_user) ON CONFLICT (id) DO NOTHING;
  PERFORM 1 FROM public.profiles WHERE id = v_user FOR UPDATE;

  -- The rows 031's delete policy lets the person delete, except (new in 035) confirmed rows
  -- on their agreed-locked days. No is_projected value counts as confirmed, as in the crew
  -- app and the guard above.
  DELETE FROM public.rotations r
   WHERE r.user_id = v_user
     AND (r.is_projected IS TRUE) = p_projected
     AND ((r.locked IS NOT TRUE AND r.created_via IS DISTINCT FROM 'manager')
          OR NOT public.is_managed_crew(v_user))
     AND NOT (r.is_projected IS NOT TRUE AND EXISTS (
           SELECT 1 FROM public.agreed_locks l
            WHERE l.user_id = v_user AND l.unlocked_at IS NULL
              AND l.start_date <= r.end_date AND l.end_date >= r.start_date));

  -- The transaction's start, to the millisecond, as the apps compare times. If the clear
  -- waited above, that only makes it earlier, so it errs towards keeping rows.
  UPDATE public.profiles p
     SET rotations_cleared_at = CASE WHEN p_projected THEN p.rotations_cleared_at
                                     ELSE GREATEST(p.rotations_cleared_at, date_trunc('milliseconds', now())) END,
         projections_cleared_at = CASE WHEN p_projected THEN GREATEST(p.projections_cleared_at, date_trunc('milliseconds', now()))
                                       ELSE p.projections_cleared_at END
   WHERE p.id = v_user
  RETURNING CASE WHEN p_projected THEN p.projections_cleared_at ELSE p.rotations_cleared_at END
    INTO v_at;

  -- New in 035: date the rows kept for an agreed lock, after the time is saved, and only
  -- those dated before it
  IF NOT p_projected THEN
    UPDATE public.rotations r
       SET updated_at = now()
     WHERE r.user_id = v_user
       AND r.is_projected IS NOT TRUE
       AND r.updated_at < v_at
       AND EXISTS (
             SELECT 1 FROM public.agreed_locks l
              WHERE l.user_id = v_user AND l.unlocked_at IS NULL
                AND l.start_date <= r.end_date AND l.end_date >= r.start_date);
  END IF;

  RETURN v_at;
END;
$$;

-- ── 5. Realtime ─────────────────────────────────────────────────────────────
-- Events follow the select policy above
DO $$
BEGIN
  IF NOT EXISTS (SELECT 1 FROM pg_publication_tables
                  WHERE pubname = 'supabase_realtime' AND schemaname = 'public'
                    AND tablename = 'agreed_locks') THEN
    ALTER PUBLICATION supabase_realtime ADD TABLE public.agreed_locks;
  END IF;
END;
$$;
