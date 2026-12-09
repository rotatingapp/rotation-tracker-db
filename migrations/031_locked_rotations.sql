-- 031: only managers lock and unlock, and while someone has a manager, locked days and days a
-- manager scheduled are the manager's.
--
-- Rules for direct writes (the crew app, and partners):
--   - Nobody creates a locked row, a row marked created_via = 'manager', or one waiting for an
--     acknowledgement. Those only come from the manager functions.
--   - Crew can't change who a row belongs to, created_via, locked or requires_ack.
--   - While the owner has a current role with a manager (is_managed_crew), they and their
--     partner can't change or delete a locked row or a manager-made row.
--   - Once nobody manages them, those rows are theirs to edit and delete. They stay marked as
--     before.
-- Rather than raise, a direct write that breaks a rule keeps the server's copy, or is skipped.
-- Installed crew apps keep running old code for weeks, and they'd retry a refused upload on
-- every sync. When an upload differed, updated_at moves, so the device downloads the
-- server's copy again.
--
-- Managers write rotations only through the manager functions, so the policies no longer let
-- them write directly. manager_delete_rotation and manager_upsert_rotation (editing a row)
-- raise SQLSTATE RT423 'Rotation is locked: unlock it first' for a locked row, after the
-- access check. manager_set_rotation_lock is unchanged.
--
-- The audit log skips updates that only moved updated_at. The vessel schedule's kept history
-- (030) ignores this migration's own clean-up writes.
--
-- One-off clean-ups at the end: rows nobody's manager locked are unlocked, and crew-made rows
-- that were marked as the manager's are marked as crew rows.
--
-- Needs 030. Run as one transaction. If it times out, nothing has changed: run it again.
DO $$
BEGIN
  IF to_regclass('public.removed_crew_history') IS NULL
     OR position('removed_crew_history' IN
                 pg_get_functiondef('public.get_vessel_rotations(uuid,date,date)'::regprocedure)) = 0 THEN
    RAISE EXCEPTION '031 needs 030: apply that first';
  END IF;
END;
$$;

-- Changing the policies waits for every rotation read and write. Don't make saves wait long.
SET LOCAL lock_timeout = '800ms';

-- ── 1. Who has a manager ────────────────────────────────────────────────────
-- True when the person has a current role on a vessel of an organisation where they've
-- accepted and an accepted manager or vessel admin exists (who can be the person themselves).
-- It only answers for the caller and the caller's partner, and is false for anyone else, so
-- nobody can find out about other people. The crew app calls it too.
CREATE FUNCTION public.is_managed_crew(p_user_id uuid)
RETURNS boolean
LANGUAGE plpgsql
STABLE
SECURITY DEFINER
SET search_path = ''
AS $$
BEGIN
  IF p_user_id IS NULL
     OR (p_user_id IS DISTINCT FROM (SELECT auth.uid())
         AND p_user_id IS DISTINCT FROM (SELECT public.get_partner_id())) THEN
    RETURN false;
  END IF;

  RETURN EXISTS (
    SELECT 1
      FROM public.crew_assignments ca
      JOIN public.crew_positions cp ON cp.id = ca.position_id
      JOIN public.vessels v ON v.id = cp.vessel_id
      JOIN public.org_memberships target ON target.org_id = v.org_id AND target.user_id = ca.user_id
     WHERE ca.user_id = p_user_id
       AND (ca.end_date IS NULL OR ca.end_date >= CURRENT_DATE)
       AND target.accepted_at IS NOT NULL
       AND EXISTS (
         SELECT 1 FROM public.org_memberships m
          WHERE m.org_id = v.org_id
            AND m.role IN ('manager', 'vessel_admin')
            AND m.accepted_at IS NOT NULL));
END;
$$;

REVOKE ALL ON FUNCTION public.is_managed_crew(uuid) FROM PUBLIC, anon, authenticated, service_role;
GRANT EXECUTE ON FUNCTION public.is_managed_crew(uuid) TO authenticated, service_role;

-- ── 2. Direct writes ────────────────────────────────────────────────────────
-- SECURITY INVOKER on purpose: current_user must be the role making the request (as 025).
-- The manager functions run as their owner, so this leaves them alone.
CREATE FUNCTION public.guard_direct_rotation_write()
RETURNS trigger
LANGUAGE plpgsql
VOLATILE
SET search_path = ''
AS $$
BEGIN
  IF current_user NOT IN ('anon', 'authenticated') THEN
    RETURN NEW;
  END IF;

  IF TG_OP = 'INSERT' THEN
    -- An upload of a row that's already here: ON CONFLICT goes on to the UPDATE rules below.
    -- Hold the row until this write ends, so it can't be deleted in between and saved as a
    -- new row as sent. If it was deleted first, it isn't found and is saved as a new row.
    PERFORM 1 FROM public.rotations r WHERE r.id = NEW.id FOR KEY SHARE;
    IF FOUND THEN
      RETURN NEW;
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

REVOKE ALL ON FUNCTION public.guard_direct_rotation_write() FROM PUBLIC, anon, authenticated, service_role;

-- BEFORE triggers run in name order, so this runs before rotations_updated_at
CREATE TRIGGER rotations_guard_direct_write
  BEFORE INSERT OR UPDATE ON public.rotations
  FOR EACH ROW EXECUTE FUNCTION public.guard_direct_rotation_write();

-- Policies: management writes only through the manager functions, so the manager arms go.
-- Updates no longer leave out locked rows: the trigger keeps them as they are, without the
-- error an upsert of one would raise. Deleting a row the manager holds affects no rows.
DROP POLICY "Users partners and managers can create rotations" ON public.rotations;
CREATE POLICY "Users and partners can create rotations" ON public.rotations
  FOR INSERT TO authenticated
  WITH CHECK ((user_id = (SELECT auth.uid())) OR (user_id = (SELECT public.get_partner_id())));

DROP POLICY "Users partners and managers can update unlocked rotations" ON public.rotations;
CREATE POLICY "Users and partners can update rotations" ON public.rotations
  FOR UPDATE TO authenticated
  USING ((user_id = (SELECT auth.uid())) OR (user_id = (SELECT public.get_partner_id())))
  WITH CHECK ((user_id = (SELECT auth.uid())) OR (user_id = (SELECT public.get_partner_id())));

DROP POLICY "Users and managers can delete rotations" ON public.rotations;
CREATE POLICY "Users can delete their rotations a manager doesn't hold" ON public.rotations
  FOR DELETE TO authenticated
  USING ((user_id = (SELECT auth.uid()))
         AND ((locked IS NOT TRUE AND created_via IS DISTINCT FROM 'manager')
              OR NOT public.is_managed_crew(user_id)));

-- ── 3. Managers unlock before editing or deleting ───────────────────────────
-- Same as 027, plus RT423 for a locked row. CREATE OR REPLACE keeps their grants.
CREATE OR REPLACE FUNCTION public.manager_delete_rotation(p_rotation_id UUID)
RETURNS VOID
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public
AS $$
DECLARE
  v_user_id UUID;
  v_locked  BOOLEAN;
BEGIN
  -- Get rotation's owner. New in 031: lock the row, so it can't be locked between the
  -- check below and the delete.
  SELECT user_id, locked INTO v_user_id, v_locked
  FROM rotations
  WHERE id = p_rotation_id
  FOR UPDATE;

  IF v_user_id IS NULL THEN
    RAISE EXCEPTION 'Rotation % not found', p_rotation_id;
  END IF;

  -- Validate caller is manager of the rotation's owner
  IF NOT is_manager_of_user(v_user_id) THEN
    RAISE EXCEPTION 'Not authorized: you don''t manage everyone involved';
  END IF;

  -- New in 031: a locked rotation must be unlocked first
  IF v_locked IS TRUE THEN
    RAISE EXCEPTION 'Rotation is locked: unlock it first' USING ERRCODE = 'RT423';
  END IF;

  -- Delete the rotation (audit trigger fires automatically via migration 010)
  DELETE FROM rotations WHERE id = p_rotation_id;
END;
$$;

CREATE OR REPLACE FUNCTION public.manager_upsert_rotation(
  p_user_id       UUID,
  p_start_date    DATE,
  p_end_date      DATE,
  p_rotation_type TEXT,
  p_crew_member   TEXT,
  p_rotation_id   UUID    DEFAULT NULL,
  p_notes         TEXT    DEFAULT NULL,
  p_location      TEXT    DEFAULT NULL,
  p_requires_ack  BOOLEAN DEFAULT false
)
RETURNS UUID
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public
AS $$
DECLARE
  v_rotation_id       UUID;
  v_locked_overlap    UUID;
  v_rotation_pair_id  UUID;
  v_partner_overlap   UUID;
  v_locked            BOOLEAN;
BEGIN
  -- Validate caller is manager of target user (P-02)
  IF NOT is_manager_of_user(p_user_id) THEN
    RAISE EXCEPTION 'Not authorized: you don''t manage everyone involved';
  END IF;

  -- New in 031: the rotation being edited must still be this person's, and unlocked. Lock
  -- it, so it can't be locked before the update below.
  IF p_rotation_id IS NOT NULL THEN
    SELECT locked INTO v_locked
    FROM rotations
    WHERE id = p_rotation_id
      AND user_id = p_user_id
    FOR UPDATE;

    IF NOT FOUND THEN
      RAISE EXCEPTION 'The schedule has changed: the rotation being edited no longer exists'
        USING ERRCODE = 'RT409';
    END IF;

    IF v_locked IS TRUE THEN
      RAISE EXCEPTION 'Rotation is locked: unlock it first' USING ERRCODE = 'RT423';
    END IF;
  END IF;

  -- P-01: Check for overlap with locked rotations (cannot overwrite locked rotations)
  SELECT id INTO v_locked_overlap
  FROM rotations
  WHERE user_id = p_user_id
    AND locked = true
    AND id != COALESCE(p_rotation_id, gen_random_uuid())
    AND NOT (end_date < p_start_date OR start_date > p_end_date)
  LIMIT 1;

  IF v_locked_overlap IS NOT NULL THEN
    RAISE EXCEPTION 'Overlaps locked rotation %', v_locked_overlap;
  END IF;

  -- P-05: Partner-pair onboard-overlap check (MROT-06)
  IF p_rotation_type = 'onboard' THEN
    v_rotation_pair_id := managed_rotation_pair(p_user_id);

    IF v_rotation_pair_id IS NOT NULL THEN
      SELECT o.rotation_id INTO v_partner_overlap
        FROM managed_onboard_rotations(v_rotation_pair_id, p_start_date, p_end_date) o
       LIMIT 1;

      IF v_partner_overlap IS NOT NULL THEN
        RAISE EXCEPTION 'Partner-pair overlap: partner is already onboard %–%', p_start_date, p_end_date;
      END IF;
    END IF;
  END IF;

  IF p_rotation_id IS NOT NULL THEN
    -- UPDATE existing rotation
    UPDATE rotations
    SET
      start_date    = p_start_date,
      end_date      = p_end_date,
      rotation_type = p_rotation_type,
      crew_member   = p_crew_member,
      notes         = p_notes,
      location      = p_location,
      requires_ack  = p_requires_ack,
      updated_at    = now()
    WHERE id = p_rotation_id
      AND user_id = p_user_id;

    IF NOT FOUND THEN
      RAISE EXCEPTION 'The schedule has changed: the rotation being edited no longer exists'
        USING ERRCODE = 'RT409';
    END IF;

    -- Content changed → any existing delivery/acknowledgement is stale.
    DELETE FROM rotation_acks WHERE rotation_id = p_rotation_id;

    v_rotation_id := p_rotation_id;
  ELSE
    -- INSERT new rotation with created_via = 'manager'
    INSERT INTO rotations (
      user_id, start_date, end_date, rotation_type, crew_member,
      notes, location, created_via, locked, requires_ack
    )
    VALUES (
      p_user_id, p_start_date, p_end_date, p_rotation_type, p_crew_member,
      p_notes, p_location, 'manager', false, p_requires_ack
    )
    RETURNING id INTO v_rotation_id;
  END IF;

  RETURN v_rotation_id;
END;
$$;

-- ── 4. The audit log ────────────────────────────────────────────────────────
-- Same as 021, except that it skips an update that only moved updated_at (an installed app
-- re-uploading a row the manager holds). That write changed nothing, so it mustn't stop Undo
-- or hide the row from the kept history. CREATE OR REPLACE keeps its grants.
CREATE OR REPLACE FUNCTION public.audit_rotation_write()
RETURNS TRIGGER
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public
AS $$
DECLARE
  v_actor_role TEXT;
  v_user_id    UUID;
  v_rotation_id UUID;
BEGIN
  -- New in 031: a write that only moved updated_at changed nothing, so it isn't recorded
  IF TG_OP = 'UPDATE' AND (to_jsonb(NEW) - 'updated_at') = (to_jsonb(OLD) - 'updated_at') THEN
    RETURN NEW;
  END IF;

  IF TG_OP = 'DELETE' THEN
    v_user_id     := OLD.user_id;
    v_rotation_id := OLD.id;
  ELSE
    v_user_id     := NEW.user_id;
    v_rotation_id := NEW.id;
  END IF;

  IF (SELECT auth.uid()) = v_user_id THEN
    v_actor_role := 'crew';
  ELSE
    v_actor_role := 'manager';
  END IF;

  INSERT INTO rotation_audit (
    rotation_id, user_id, actor_id, actor_role, action, before_data, after_data, batch_id
  )
  VALUES (
    v_rotation_id,
    v_user_id,
    (SELECT auth.uid()),
    v_actor_role,
    TG_OP,
    CASE WHEN TG_OP = 'INSERT' THEN NULL ELSE to_jsonb(OLD) END,
    CASE WHEN TG_OP = 'DELETE' THEN NULL ELSE to_jsonb(NEW) END,
    NULLIF(current_setting('app.rotation_batch_id', true), '')::uuid
  );

  IF TG_OP = 'DELETE' THEN RETURN OLD; ELSE RETURN NEW; END IF;
END;
$$;

-- ── 5. The vessel schedule ──────────────────────────────────────────────────
-- Same as 030, except that the kept history ignores this migration's clean-up writes below.
-- CREATE OR REPLACE keeps its grants.
CREATE OR REPLACE FUNCTION public.get_vessel_rotations(p_vessel_id uuid, p_start_date date, p_end_date date)
 RETURNS TABLE(rotation_id uuid, user_id uuid, start_date date, end_date date, rotation_type text, crew_member text, is_projected boolean, display_name text, avatar_url text, position_title text, position_sort_order integer, locked boolean)
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'public'
AS $function$
BEGIN
  IF NOT EXISTS (
    SELECT 1 FROM vessels v
    JOIN org_memberships m ON m.org_id = v.org_id
    WHERE v.id = p_vessel_id
      AND m.user_id = (SELECT auth.uid())
      AND m.role IN ('manager', 'vessel_admin')
      AND m.accepted_at IS NOT NULL
  ) THEN
    RAISE EXCEPTION 'Not authorized: caller doesn''t manage this vessel';
  END IF;

  RETURN QUERY
  SELECT
    r.id           AS rotation_id,
    r.user_id,
    r.start_date,
    CASE WHEN target.accepted_at IS NULL THEN LEAST(r.end_date, (
           -- Their last day in this organisation, across all their kept roles
           SELECT max(LEAST(k.until, ka.end_date))
             FROM removed_crew_history k
             JOIN crew_assignments ka ON ka.id = k.assignment_id
            WHERE ka.user_id = r.user_id AND k.org_id = v.org_id))
         ELSE r.end_date END AS end_date,
    r.rotation_type,
    r.crew_member,
    r.is_projected,
    p.display_name,
    p.avatar_url,
    cp.title       AS position_title,
    cp.sort_order  AS position_sort_order,
    r.locked
  FROM rotations r
  JOIN profiles p ON p.id = r.user_id
  JOIN crew_assignments ca ON ca.user_id = r.user_id
  JOIN crew_positions cp ON cp.id = ca.position_id
  JOIN vessels v ON v.id = cp.vessel_id
  LEFT JOIN org_memberships target ON target.org_id = v.org_id AND target.user_id = r.user_id
  LEFT JOIN removed_crew_history kept ON kept.assignment_id = ca.id AND kept.org_id = v.org_id
  WHERE cp.vessel_id = p_vessel_id
    AND (ca.end_date IS NULL OR ca.end_date >= p_start_date)
    AND ca.start_date <= p_end_date
    AND r.end_date >= p_start_date
    AND r.start_date <= p_end_date
    AND r.is_projected = false
    AND (
      (
        target.accepted_at IS NOT NULL
        AND (
          ca.end_date IS NULL
          OR ca.end_date >= CURRENT_DATE
          OR (
            r.start_date <= ca.end_date
            AND r.end_date >= ca.start_date
            AND NOT EXISTS (
              SELECT 1 FROM rotation_audit a
               WHERE a.rotation_id = r.id
                 AND a.actor_id IS DISTINCT FROM '00000000-0000-0000-0000-000000000031'::uuid
                 AND (a.created_at >= (ca.end_date + 1)::timestamp AT TIME ZONE 'UTC') IS NOT FALSE)
          )
        )
      )
      OR (
        kept.until IS NOT NULL
        AND r.start_date <= LEAST(kept.until, ca.end_date)
        AND r.end_date >= ca.start_date
        AND NOT EXISTS (
          SELECT 1 FROM rotation_audit a
           WHERE a.rotation_id = r.id
             AND a.actor_id IS DISTINCT FROM '00000000-0000-0000-0000-000000000031'::uuid
             AND (a.created_at >= (LEAST(kept.until, ca.end_date) + 1)::timestamp AT TIME ZONE 'UTC') IS NOT FALSE)
      )
    )
  ORDER BY cp.sort_order, r.start_date;
END;
$function$;

-- ── 6. One-off clean-ups ────────────────────────────────────────────────────
-- Recorded in the audit log as a made-up user that nobody can sign in as, in a batch of its
-- own, so nobody can undo them, and the kept history above ignores them. updated_at moves,
-- so devices download the changed rows. The settings are cleared again at the end.
DO $$
DECLARE
  c_actor CONSTANT text := '00000000-0000-0000-0000-000000000031';
BEGIN
  PERFORM set_config('request.jwt.claims', json_build_object('sub', c_actor)::text, true);
  PERFORM set_config('app.rotation_batch_id', c_actor, true);

  -- Only managers lock. Before 031, an update could only lock a row through
  -- manager_set_rotation_lock, which records an update from unlocked to locked, and a manager
  -- could also add a row already locked. Unlock every other locked row, whatever its dates.
  UPDATE public.rotations r
     SET locked = false
   WHERE r.locked IS TRUE
     AND NOT EXISTS (
       SELECT 1 FROM public.rotation_audit a
        WHERE a.rotation_id = r.id
          AND a.action = 'UPDATE'
          AND (a.after_data->>'locked') = 'true'
          AND (a.before_data->>'locked') IS DISTINCT FROM 'true')
     AND NOT EXISTS (
       SELECT 1 FROM public.rotation_audit a
         JOIN public.org_memberships mm ON mm.user_id = a.actor_id
                                       AND mm.role IN ('manager', 'vessel_admin')
         JOIN public.org_memberships om ON om.org_id = mm.org_id AND om.user_id = r.user_id
        WHERE a.rotation_id = r.id
          AND a.action = 'INSERT'
          AND (a.after_data->>'locked') = 'true'
          AND a.actor_id <> r.user_id);

  -- Rows the person added themselves, marked as the manager's, are crew rows. Leave rows of
  -- anyone who manages, or has made an organisation or written manager rows for someone else.
  UPDATE public.rotations r
     SET created_via = 'crew',
         requires_ack = false
   WHERE r.created_via = 'manager'
     AND (SELECT a.actor_id FROM public.rotation_audit a
           WHERE a.rotation_id = r.id AND a.action = 'INSERT'
           ORDER BY a.seq
           LIMIT 1) = r.user_id
     AND NOT EXISTS (SELECT 1 FROM public.org_memberships om
                      WHERE om.user_id = r.user_id AND om.role IN ('manager', 'vessel_admin'))
     AND NOT EXISTS (SELECT 1 FROM public.organizations o WHERE o.created_by = r.user_id)
     AND NOT EXISTS (SELECT 1 FROM public.rotation_audit a
                      WHERE a.actor_id = r.user_id
                        AND a.user_id <> r.user_id
                        AND (a.after_data->>'created_via') = 'manager');

  PERFORM set_config('app.rotation_batch_id', '', true);
  PERFORM set_config('request.jwt.claims', '', true);
END;
$$;
