-- 033: roles, kept history and one vessel per organisation.
--
-- 1. An organisation has one vessel, and nobody deletes a vessel through the API. A
--    vessel's organisation and a position's vessel can't be changed through the API.
-- 2. Only roles held while the person was accepted count. A role that ended before the day
--    they accepted (UTC) isn't in the vessel schedule or in what's kept when they're
--    removed. A role still running that day counts in full. Someone who accepts and is
--    removed on the same day keeps nothing.
-- 3. Once a role has ended, its end date can only stay or move earlier (RT410). A current
--    role can still be ended, or have its end date moved or cleared. To bring someone
--    back, add a new role.
-- 4. A role kept after its person was removed (025, 030) can't be deleted or have its end
--    date changed through the API (RT412), and neither can its position be deleted.
--    Deleting the organisation or the person's account still removes everything.
-- 5. manager_reassign_role ends a person's open roles and adds the new one in one step.
--
-- Replaced (CREATE OR REPLACE keeps their grants): end_assignments_after_membership(),
-- get_vessel_rotations(uuid, date, date).
-- New functions: has_kept_history, guard_role_changes, keep_vessel_and_position_owner,
-- manager_reassign_role.
-- New triggers: crew_assignments_guard_changes, crew_positions_guard_delete,
-- vessels_keep_org, crew_positions_keep_vessel.
-- New index: vessels_one_per_org. Dropped policy: "Managers can delete vessels".
-- 031 and 032 behave as before.
--
-- Needs 032. Run as one transaction. It changes nothing if an organisation has more than one
-- vessel, if a kept role is still current, or if vessels has a delete policy other than
-- "Managers can delete vessels" (a FOR ALL policy counts). If it times out, nothing has
-- changed: run it again.
DO $$
BEGIN
  IF to_regprocedure('public.clear_my_rotations(boolean)') IS NULL THEN
    RAISE EXCEPTION '033 needs 032: apply that first';
  END IF;
  IF EXISTS (SELECT 1 FROM public.vessels GROUP BY org_id HAVING count(*) > 1) THEN
    RAISE EXCEPTION '033: an organisation has more than one vessel, so nothing was changed';
  END IF;
  IF EXISTS (
    SELECT 1 FROM public.removed_crew_history k
      JOIN public.crew_assignments ca ON ca.id = k.assignment_id
     WHERE ca.end_date IS NULL OR ca.end_date >= CURRENT_DATE
  ) THEN
    RAISE EXCEPTION '033: a kept role is still current, so nothing was changed';
  END IF;
  IF EXISTS (
    SELECT 1 FROM pg_catalog.pg_policy p
     WHERE p.polrelid = 'public.vessels'::regclass
       AND p.polcmd IN ('d', '*')
       AND p.polname <> 'Managers can delete vessels'
  ) THEN
    RAISE EXCEPTION '033: vessels has another delete policy, so nothing was changed';
  END IF;
END;
$$;

SET LOCAL lock_timeout = '800ms';

-- ── 1. One vessel per organisation ──────────────────────────────────────────
CREATE UNIQUE INDEX vessels_one_per_org ON public.vessels (org_id);
DROP POLICY "Managers can delete vessels" ON public.vessels;

-- A vessel stays in its organisation and a position on its vessel. SECURITY INVOKER on
-- purpose, as keep_org_creator (025): current_user must be the role making the request.
CREATE FUNCTION public.keep_vessel_and_position_owner()
RETURNS trigger
LANGUAGE plpgsql
SET search_path = ''
AS $$
BEGIN
  IF current_user IN ('anon', 'authenticated') THEN
    RAISE EXCEPTION 'A vessel or position can''t be moved to another owner' USING ERRCODE = '42501';
  END IF;
  RETURN NEW;
END;
$$;

REVOKE ALL ON FUNCTION public.keep_vessel_and_position_owner() FROM PUBLIC, anon, authenticated, service_role;

CREATE TRIGGER vessels_keep_org
  BEFORE UPDATE ON public.vessels
  FOR EACH ROW WHEN (NEW.org_id IS DISTINCT FROM OLD.org_id)
  EXECUTE FUNCTION public.keep_vessel_and_position_owner();

CREATE TRIGGER crew_positions_keep_vessel
  BEFORE UPDATE ON public.crew_positions
  FOR EACH ROW WHEN (NEW.vessel_id IS DISTINCT FROM OLD.vessel_id)
  EXECUTE FUNCTION public.keep_vessel_and_position_owner();

-- ── 2. Only roles held while accepted ───────────────────────────────────────
-- Same as 025, except that only roles that ran on or after the day they accepted are kept.
CREATE OR REPLACE FUNCTION public.end_assignments_after_membership()
RETURNS trigger
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = ''
AS $$
BEGIN
  DELETE FROM public.crew_assignments ca
   USING public.crew_positions cp, public.vessels v
   WHERE cp.id = ca.position_id AND v.id = cp.vessel_id
     AND v.org_id = OLD.org_id AND ca.user_id = OLD.user_id
     AND ca.start_date >= CURRENT_DATE;

  UPDATE public.crew_assignments ca
     SET end_date = CURRENT_DATE - 1
    FROM public.crew_positions cp, public.vessels v
   WHERE cp.id = ca.position_id AND v.id = cp.vessel_id
     AND v.org_id = OLD.org_id AND ca.user_id = OLD.user_id
     AND (ca.end_date IS NULL OR ca.end_date >= CURRENT_DATE);

  IF OLD.accepted_at IS NOT NULL THEN
    INSERT INTO public.removed_crew_history (assignment_id, org_id, until)
    SELECT ca.id, OLD.org_id, ca.end_date
      FROM public.crew_assignments ca
      JOIN public.crew_positions cp ON cp.id = ca.position_id
      JOIN public.vessels v ON v.id = cp.vessel_id
     WHERE v.org_id = OLD.org_id AND ca.user_id = OLD.user_id
       AND ca.end_date IS NOT NULL
       AND ca.end_date >= (OLD.accepted_at AT TIME ZONE 'UTC')::date
    ON CONFLICT (assignment_id) DO UPDATE
      SET until = GREATEST(public.removed_crew_history.until, EXCLUDED.until)
      WHERE public.removed_crew_history.org_id = EXCLUDED.org_id;
  END IF;

  RETURN NULL;
END;
$$;

-- Same as 031, except that an ended role only counts if it ran on or after the day the
-- person accepted.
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
            ca.end_date >= (target.accepted_at AT TIME ZONE 'UTC')::date
            AND r.start_date <= ca.end_date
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

-- ── 3 and 4. Ended and kept roles ───────────────────────────────────────────
-- True if the role, or a role in the position, is kept for someone who was removed. Only
-- the organisation's managers and vessel admins can get true.
CREATE FUNCTION public.has_kept_history(p_assignment_id uuid, p_position_id uuid)
RETURNS boolean
LANGUAGE sql
STABLE
SECURITY DEFINER
SET search_path = ''
AS $$
  SELECT EXISTS (
    SELECT 1
      FROM public.removed_crew_history k
      JOIN public.crew_assignments ca ON ca.id = k.assignment_id
      JOIN public.crew_positions cp ON cp.id = ca.position_id
      JOIN public.vessels v ON v.id = cp.vessel_id
      JOIN public.org_memberships m ON m.org_id = v.org_id
     WHERE (ca.id = p_assignment_id OR ca.position_id = p_position_id)
       AND m.user_id = (SELECT auth.uid())
       AND m.role IN ('manager', 'vessel_admin')
       AND m.accepted_at IS NOT NULL);
$$;

REVOKE ALL ON FUNCTION public.has_kept_history(uuid, uuid) FROM PUBLIC, anon, authenticated, service_role;
GRANT EXECUTE ON FUNCTION public.has_kept_history(uuid, uuid) TO authenticated;

-- SECURITY INVOKER on purpose: current_user must be the role making the request. The
-- database's own functions, cascades from deleting an organisation or account, and the
-- service role aren't limited.
CREATE FUNCTION public.guard_role_changes()
RETURNS trigger
LANGUAGE plpgsql
SET search_path = ''
AS $$
BEGIN
  IF current_user NOT IN ('anon', 'authenticated') THEN
    RETURN COALESCE(NEW, OLD);
  END IF;

  IF TG_TABLE_NAME = 'crew_positions' THEN
    IF public.has_kept_history(NULL, OLD.id) THEN
      RAISE EXCEPTION 'This position has a role kept for someone who was removed'
        USING ERRCODE = 'RT412';
    END IF;
    RETURN OLD;
  END IF;

  IF TG_OP = 'UPDATE' AND NEW.end_date IS NOT DISTINCT FROM OLD.end_date THEN
    RETURN NEW;
  END IF;
  IF public.has_kept_history(OLD.id, NULL) THEN
    RAISE EXCEPTION 'This role is kept for someone who was removed' USING ERRCODE = 'RT412';
  END IF;
  IF TG_OP = 'UPDATE' AND OLD.end_date < CURRENT_DATE
     AND (NEW.end_date IS NULL OR NEW.end_date > OLD.end_date) THEN
    RAISE EXCEPTION 'This role has ended: add a new role instead' USING ERRCODE = 'RT410';
  END IF;
  RETURN COALESCE(NEW, OLD);
END;
$$;

REVOKE ALL ON FUNCTION public.guard_role_changes() FROM PUBLIC, anon, authenticated, service_role;

CREATE TRIGGER crew_assignments_guard_changes
  BEFORE UPDATE OR DELETE ON public.crew_assignments
  FOR EACH ROW EXECUTE FUNCTION public.guard_role_changes();

CREATE TRIGGER crew_positions_guard_delete
  BEFORE DELETE ON public.crew_positions
  FOR EACH ROW EXECUTE FUNCTION public.guard_role_changes();

-- ── 5. Reassign ─────────────────────────────────────────────────────────────
-- Moves someone's open role to another position in the same organisation from p_start_date,
-- and returns the new role. Every open role they have there ends the day before; one that
-- wouldn't have started by then is replaced instead. Rotations aren't changed.
--   RT409: the role is gone, has ended or isn't the caller's to change, or they already
--          hold that position.
--   42501: the position isn't in the role's organisation, or they can't be given it.
CREATE FUNCTION public.manager_reassign_role(p_assignment_id uuid, p_position_id uuid, p_start_date date)
RETURNS uuid
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = ''
AS $$
DECLARE
  v_old public.crew_assignments%ROWTYPE;
  v_org uuid;
  v_role record;
  v_new uuid;
BEGIN
  IF p_assignment_id IS NULL OR p_position_id IS NULL OR p_start_date IS NULL THEN
    RAISE EXCEPTION 'Reassign needs a role, a position and a start date' USING ERRCODE = '22004';
  END IF;

  -- The same answer for a role that's gone and one that isn't the caller's
  SELECT * INTO v_old FROM public.crew_assignments WHERE id = p_assignment_id;
  IF NOT FOUND OR NOT public.can_assign(v_old.position_id, v_old.user_id) THEN
    RAISE EXCEPTION 'This role has changed or isn''t yours, so nothing was saved' USING ERRCODE = 'RT409';
  END IF;

  SELECT v.org_id INTO v_org
    FROM public.crew_positions cp JOIN public.vessels v ON v.id = cp.vessel_id
   WHERE cp.id = v_old.position_id;
  IF NOT public.can_assign(p_position_id, v_old.user_id)
     OR NOT EXISTS (SELECT 1 FROM public.crew_positions cp JOIN public.vessels v ON v.id = cp.vessel_id
                     WHERE cp.id = p_position_id AND v.org_id = v_org) THEN
    RAISE EXCEPTION 'Not authorized: that position isn''t in this role''s organisation' USING ERRCODE = '42501';
  END IF;

  -- One change at a time to the person's roles in the organisation, removal included
  PERFORM 1 FROM public.org_memberships m WHERE m.org_id = v_org AND m.user_id = v_old.user_id FOR UPDATE;
  IF FOUND THEN
    SELECT * INTO v_old FROM public.crew_assignments WHERE id = p_assignment_id FOR UPDATE;
  END IF;
  IF NOT FOUND OR v_old.end_date IS NOT NULL THEN
    RAISE EXCEPTION 'This role has changed or isn''t yours, so nothing was saved' USING ERRCODE = 'RT409';
  END IF;

  IF p_position_id = v_old.position_id OR EXISTS (
       SELECT 1 FROM public.crew_assignments ca
        WHERE ca.user_id = v_old.user_id AND ca.position_id = p_position_id AND ca.end_date IS NULL) THEN
    RAISE EXCEPTION 'They already hold that position, so nothing was saved' USING ERRCODE = 'RT409';
  END IF;

  FOR v_role IN
    SELECT ca.id, ca.start_date
      FROM public.crew_assignments ca
      JOIN public.crew_positions cp ON cp.id = ca.position_id
      JOIN public.vessels v ON v.id = cp.vessel_id
     WHERE ca.user_id = v_old.user_id AND v.org_id = v_org AND ca.end_date IS NULL
       FOR UPDATE OF ca
  LOOP
    IF p_start_date > v_role.start_date THEN
      UPDATE public.crew_assignments SET end_date = p_start_date - 1, updated_at = now() WHERE id = v_role.id;
    ELSE
      DELETE FROM public.crew_assignments WHERE id = v_role.id;
    END IF;
  END LOOP;

  INSERT INTO public.crew_assignments (position_id, user_id, start_date)
  VALUES (p_position_id, v_old.user_id, p_start_date)
  RETURNING id INTO v_new;
  RETURN v_new;
END;
$$;

REVOKE ALL ON FUNCTION public.manager_reassign_role(uuid, uuid, date) FROM PUBLIC, anon, authenticated, service_role;
GRANT EXECUTE ON FUNCTION public.manager_reassign_role(uuid, uuid, date) TO authenticated;
