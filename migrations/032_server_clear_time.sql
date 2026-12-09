-- 032: Reset All is timed by the server's clock.
--
-- clear_my_rotations(p_projected) deletes the caller's rows of one type (the rows 031's delete
-- policy lets them delete) and saves the server's time in profiles.rotations_cleared_at or
-- profiles.projections_cleared_at. Only that function writes those columns. The person and
-- their partner can read them, through the profiles select policy.
--
-- A direct write that adds a row which isn't on the server, made and last changed before its
-- owner's last clear of its type, is skipped without an error, as 031 skips rows it won't
-- save. Rows already on the server, the manager functions and the service role aren't
-- affected. A row with no is_projected value counts as confirmed, as in the crew app.
--
-- Clear Future, Clear Last and single deletes keep using direct deletes, and set no time.
--
-- Needs 031. Run as one transaction. Adding the columns briefly locks profiles: if it times
-- out, nothing has changed, so run it again.
DO $$
BEGIN
  IF to_regprocedure('public.is_managed_crew(uuid)') IS NULL THEN
    RAISE EXCEPTION '032 needs 031: apply that first';
  END IF;
END;
$$;

SET LOCAL lock_timeout = '800ms';

-- ── 1. The clear times ──────────────────────────────────────────────────────
ALTER TABLE public.profiles
  ADD COLUMN rotations_cleared_at   timestamptz,
  ADD COLUMN projections_cleared_at timestamptz;

-- Direct writes keep them as they are. SECURITY INVOKER on purpose, as 031's guard:
-- current_user must be the role making the request.
CREATE FUNCTION public.guard_profile_clear_times()
RETURNS trigger
LANGUAGE plpgsql
SET search_path = ''
AS $$
BEGIN
  IF current_user IN ('anon', 'authenticated') THEN
    IF TG_OP = 'INSERT' THEN
      NEW.rotations_cleared_at := NULL;
      NEW.projections_cleared_at := NULL;
    ELSE
      NEW.rotations_cleared_at := OLD.rotations_cleared_at;
      NEW.projections_cleared_at := OLD.projections_cleared_at;
    END IF;
  END IF;
  RETURN NEW;
END;
$$;

REVOKE ALL ON FUNCTION public.guard_profile_clear_times() FROM PUBLIC, anon, authenticated, service_role;

CREATE TRIGGER profiles_guard_clear_times
  BEFORE INSERT OR UPDATE ON public.profiles
  FOR EACH ROW EXECUTE FUNCTION public.guard_profile_clear_times();

-- The person's last clear of one type, for the caller or the caller's partner (NULL for
-- anyone else). It holds their profile (FOR KEY SHARE) until the write ends, so a clear can't
-- run in between: see clear_my_rotations. The crew app's settings upload sets every column it
-- sends, id included, so it waits for that hold too, briefly. Neither touches the other's
-- rows afterwards, so they can't deadlock.
-- SECURITY DEFINER: a row hold applies the update policy too, and only the person can update
-- their profile.
CREATE FUNCTION public.rotation_clear_time(p_user_id uuid, p_projected boolean)
RETURNS timestamptz
LANGUAGE plpgsql
VOLATILE
SECURITY DEFINER
SET search_path = ''
AS $$
DECLARE
  v_at timestamptz;
BEGIN
  IF p_user_id IS NULL
     OR (p_user_id IS DISTINCT FROM (SELECT auth.uid())
         AND p_user_id IS DISTINCT FROM (SELECT public.get_partner_id())) THEN
    RETURN NULL;
  END IF;
  SELECT CASE WHEN p_projected THEN p.projections_cleared_at ELSE p.rotations_cleared_at END
    INTO v_at
    FROM public.profiles p
   WHERE p.id = p_user_id
     FOR KEY SHARE;
  RETURN v_at;
END;
$$;

-- authenticated: 031's guard runs as the caller and calls it
REVOKE ALL ON FUNCTION public.rotation_clear_time(uuid, boolean) FROM PUBLIC, anon, authenticated, service_role;
GRANT EXECUTE ON FUNCTION public.rotation_clear_time(uuid, boolean) TO authenticated, service_role;

-- ── 2. Reset All ────────────────────────────────────────────────────────────
-- Returns the time saved. It never moves back.
CREATE FUNCTION public.clear_my_rotations(p_projected boolean)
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
  -- rotation_clear_time), so it can't be saved between the delete and the time.
  INSERT INTO public.profiles (id) VALUES (v_user) ON CONFLICT (id) DO NOTHING;
  PERFORM 1 FROM public.profiles WHERE id = v_user FOR UPDATE;

  -- The rows 031's delete policy lets the person delete. No is_projected value counts as
  -- confirmed, as in the crew app and the guard below.
  DELETE FROM public.rotations r
   WHERE r.user_id = v_user
     AND (r.is_projected IS TRUE) = p_projected
     AND ((r.locked IS NOT TRUE AND r.created_via IS DISTINCT FROM 'manager')
          OR NOT public.is_managed_crew(v_user));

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

  RETURN v_at;
END;
$$;

REVOKE ALL ON FUNCTION public.clear_my_rotations(boolean) FROM PUBLIC, anon, authenticated, service_role;
GRANT EXECUTE ON FUNCTION public.clear_my_rotations(boolean) TO authenticated, service_role;

-- ── 3. Direct writes ────────────────────────────────────────────────────────
-- Same as 031, plus the clear check for a new row. CREATE OR REPLACE keeps the trigger and
-- the function's grants.
CREATE OR REPLACE FUNCTION public.guard_direct_rotation_write()
RETURNS trigger
LANGUAGE plpgsql
VOLATILE
SET search_path = ''
AS $$
DECLARE
  v_cleared timestamptz;
BEGIN
  IF current_user NOT IN ('anon', 'authenticated') THEN
    RETURN NEW;
  END IF;

  IF TG_OP = 'INSERT' THEN
    -- New in 032: the owner's last clear of this type. Read first, so the profile is always
    -- held before any rotation is.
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
    -- New in 032: made and last changed before that clear, so the clear removed it or it was
    -- waiting on a device then. It isn't saved, and the device drops it at its next download.
    IF (NEW.created_at < v_cleared AND NEW.updated_at < v_cleared) IS TRUE THEN
      RETURN NULL;
    END IF;
    -- A new row marked as the manager's (an old app's piece of a manager's day): while the
    -- person has a manager, it isn't saved, and the device drops it at its next download.
    IF NEW.created_via IS NOT DISTINCT FROM 'manager' AND public.is_managed_crew(NEW.user_id) THEN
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
  RETURN NEW;
END;
$$;
