-- 034: the crew member's manager access switch, and leaving an organisation.
--
-- One switch per organisation membership: org_memberships.manager_access_paused_at.
--   NULL    = on. Managers of that organisation have 027's access, as before.
--   a time  = off since then. Managers of that organisation get nothing new:
--     - is_manager_of_user is false for the person, so the direct reads (rotations,
--       rotation_audit, rotation_acks, important_dates, share_links) return nothing and every
--       manager write function refuses (save, bulk, batch, Undo, delete, lock, unlock,
--       important dates).
--     - The vessel schedule shows their past up to the day before the pause (UTC), as written
--       before that day, plus the days a manager scheduled or locked, at full length and
--       read-only. Nothing written on or after the pause day, and never projections.
--     - The pair check only counts the person's onboard days that a manager scheduled or
--       locked.
-- Only an accepted crew (non-manager) membership can be off, so accepting always starts on.
-- Only the person changes it, through set_manager_access. Off again keeps the first time.
-- Every existing row starts on. Days a manager scheduled or locked stay the manager's on the
-- crew side while it's off (is_managed_crew is unchanged).
--
-- leave_organisation deletes the caller's own accepted crew membership. The 025/033 trigger
-- then ends their roles yesterday, deletes future ones and keeps their history, which now
-- stops at the day before the pause if they left or were removed while it was off.
--
-- Accepting another organisation's invite gives that organisation's managers access as
-- usual: the switch is per organisation.
--
-- New: column org_memberships.manager_access_paused_at, constraint
-- manager_access_only_for_accepted_crew, functions set_manager_access(uuid, boolean) and
-- leave_organisation(uuid) (signed-in users only).
-- Replaced (CREATE OR REPLACE keeps their grants): is_manager_of_user(uuid),
-- managed_rotation_pair(uuid), managed_onboard_rotations(uuid, date, date),
-- end_assignments_after_membership(), get_vessel_rotations(uuid, date, date).
-- Not changed: is_managed_crew, the 031/032 guard and policies, clear_my_rotations,
-- can_assign, manager_reassign_role, events, lookups, share_links and get_shared_calendar.
--
-- Needs 033. Run as one transaction. Adding the column briefly locks org_memberships: if it
-- times out, nothing has changed, so run it again.
DO $$
BEGIN
  IF to_regprocedure('public.manager_reassign_role(uuid,uuid,date)') IS NULL THEN
    RAISE EXCEPTION '034 needs 033: apply that first';
  END IF;
END;
$$;

SET LOCAL lock_timeout = '800ms';

-- ── 1. The switch ───────────────────────────────────────────────────────────
ALTER TABLE public.org_memberships
  ADD COLUMN manager_access_paused_at timestamptz,
  ADD CONSTRAINT manager_access_only_for_accepted_crew CHECK (
    manager_access_paused_at IS NULL
    OR (accepted_at IS NOT NULL AND role NOT IN ('manager', 'vessel_admin')));

-- Off twice keeps the first time, so the manager's cut-off never moves later while it's off.
CREATE FUNCTION public.set_manager_access(p_org_id uuid, p_on boolean)
RETURNS timestamptz
LANGUAGE plpgsql
VOLATILE
SECURITY DEFINER
SET search_path = ''
AS $$
DECLARE
  v_id uuid;
  v_at timestamptz;
BEGIN
  IF (SELECT auth.uid()) IS NULL OR p_org_id IS NULL OR p_on IS NULL THEN
    RAISE EXCEPTION 'Not allowed' USING ERRCODE = '42501';
  END IF;
  SELECT m.id INTO v_id FROM public.org_memberships m
   WHERE m.org_id = p_org_id AND m.user_id = (SELECT auth.uid())
     AND m.accepted_at IS NOT NULL AND m.role NOT IN ('manager', 'vessel_admin')
     FOR UPDATE;
  IF NOT FOUND THEN
    RAISE EXCEPTION 'You can only change this for an organisation you have joined as crew'
      USING ERRCODE = 'RT409';
  END IF;
  UPDATE public.org_memberships m
     SET manager_access_paused_at = CASE WHEN p_on THEN NULL
                                         ELSE COALESCE(m.manager_access_paused_at, now()) END
   WHERE m.id = v_id
  RETURNING m.manager_access_paused_at INTO v_at;
  RETURN v_at;
END;
$$;
REVOKE ALL ON FUNCTION public.set_manager_access(uuid, boolean) FROM PUBLIC, anon, authenticated, service_role;
GRANT EXECUTE ON FUNCTION public.set_manager_access(uuid, boolean) TO authenticated;

-- Leaving: the same as a manager removing them (025/033 trigger ends roles, keeps history).
CREATE FUNCTION public.leave_organisation(p_org_id uuid)
RETURNS boolean
LANGUAGE plpgsql
VOLATILE
SECURITY DEFINER
SET search_path = ''
AS $$
BEGIN
  IF (SELECT auth.uid()) IS NULL OR p_org_id IS NULL THEN
    RAISE EXCEPTION 'Not allowed' USING ERRCODE = '42501';
  END IF;
  DELETE FROM public.org_memberships m
   WHERE m.org_id = p_org_id AND m.user_id = (SELECT auth.uid())
     AND m.accepted_at IS NOT NULL AND m.role NOT IN ('manager', 'vessel_admin');
  RETURN FOUND;
END;
$$;
REVOKE ALL ON FUNCTION public.leave_organisation(uuid) FROM PUBLIC, anon, authenticated, service_role;
GRANT EXECUTE ON FUNCTION public.leave_organisation(uuid) TO authenticated;

-- ── 2. Who a manager can access: 027 plus "switch on" ───────────────────────
CREATE OR REPLACE FUNCTION public.is_manager_of_user(p_target_user_id UUID)
RETURNS BOOLEAN
LANGUAGE plpgsql
SECURITY DEFINER
STABLE
SET search_path = public
AS $$
DECLARE result BOOLEAN;
BEGIN
  SELECT EXISTS (
    SELECT 1
    FROM crew_assignments ca
    JOIN crew_positions cp ON cp.id = ca.position_id
    JOIN vessels v ON v.id = cp.vessel_id
    JOIN org_memberships om ON om.org_id = v.org_id
    JOIN org_memberships target ON target.org_id = v.org_id AND target.user_id = ca.user_id
    WHERE ca.user_id = p_target_user_id
      AND (ca.end_date IS NULL OR ca.end_date >= CURRENT_DATE)
      AND om.user_id = (SELECT auth.uid())
      AND om.role IN ('manager', 'vessel_admin')
      AND om.accepted_at IS NOT NULL
      AND target.accepted_at IS NOT NULL
      AND target.manager_access_paused_at IS NULL
  ) INTO result;
  RETURN result;
END;
$$;

CREATE OR REPLACE FUNCTION public.managed_rotation_pair(p_user_id uuid)
RETURNS uuid
LANGUAGE sql
STABLE
SECURITY DEFINER
SET search_path = ''
AS $$
  SELECT cp.rotation_pair_id
    FROM public.crew_assignments ca
    JOIN public.crew_positions cp ON cp.id = ca.position_id
    JOIN public.vessels v ON v.id = cp.vessel_id
    JOIN public.org_memberships m ON m.org_id = v.org_id
    JOIN public.org_memberships target ON target.org_id = v.org_id AND target.user_id = ca.user_id
   WHERE ca.user_id = p_user_id
     AND (ca.end_date IS NULL OR ca.end_date >= CURRENT_DATE)
     AND m.user_id = (SELECT auth.uid())
     AND m.role IN ('manager', 'vessel_admin')
     AND m.accepted_at IS NOT NULL
     AND target.accepted_at IS NOT NULL
     AND target.manager_access_paused_at IS NULL
   ORDER BY ca.start_date, ca.id
   LIMIT 1;
$$;

CREATE OR REPLACE FUNCTION public.managed_onboard_rotations(p_position_id uuid, p_start_date date, p_end_date date)
RETURNS TABLE(rotation_id uuid) LANGUAGE sql STABLE SECURITY DEFINER SET search_path = '' AS $$
  SELECT r.id
    FROM public.crew_assignments ca
    JOIN public.crew_positions cp ON cp.id = ca.position_id
    JOIN public.vessels v ON v.id = cp.vessel_id
    JOIN public.org_memberships m ON m.org_id = v.org_id
    JOIN public.org_memberships target ON target.org_id = v.org_id AND target.user_id = ca.user_id
    JOIN public.rotations r ON r.user_id = ca.user_id
   WHERE ca.position_id = p_position_id
     AND (ca.end_date IS NULL OR ca.end_date >= CURRENT_DATE)
     AND m.user_id = (SELECT auth.uid())
     AND m.role IN ('manager', 'vessel_admin')
     AND m.accepted_at IS NOT NULL
     AND target.accepted_at IS NOT NULL
     -- paused: only the days the manager holds still count (they're the manager's own plan)
     AND (target.manager_access_paused_at IS NULL
          OR r.locked IS TRUE OR r.created_via IS NOT DISTINCT FROM 'manager')
     AND r.rotation_type = 'onboard'
     AND r.is_projected IS NOT TRUE
     AND NOT (r.end_date < p_start_date OR r.start_date > p_end_date);
$$;

-- ── 3. Removal or leaving while off: keep only what the manager could see ───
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
    SELECT ca.id, OLD.org_id,
           -- New in 034: never past the day before access went off
           LEAST(ca.end_date, (OLD.manager_access_paused_at AT TIME ZONE 'UTC')::date - 1)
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

-- ── 4. The vessel schedule: 033 plus the switch ─────────────────────────────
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
           SELECT max(LEAST(k.until, ka.end_date))
             FROM removed_crew_history k
             JOIN crew_assignments ka ON ka.id = k.assignment_id
            WHERE ka.user_id = r.user_id AND k.org_id = v.org_id))
         -- New in 034: off, so cut at the day before
         WHEN target.manager_access_paused_at IS NOT NULL AND r.locked IS NOT TRUE AND r.created_via IS DISTINCT FROM 'manager' THEN
           LEAST(r.end_date, (target.manager_access_paused_at AT TIME ZONE 'UTC')::date - 1)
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
        AND target.manager_access_paused_at IS NULL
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
      -- New in 034: off. The same rule as an ended role, ending the day before it went off.
      OR (
        target.accepted_at IS NOT NULL
        AND target.manager_access_paused_at IS NOT NULL
        AND (ca.end_date IS NULL OR ca.end_date >= (target.accepted_at AT TIME ZONE 'UTC')::date)
        AND (r.start_date <= LEAST(ca.end_date, (target.manager_access_paused_at AT TIME ZONE 'UTC')::date - 1)
             -- days the manager holds: the manager's own plan, which crew can't change while managed
             OR ((r.locked IS TRUE OR r.created_via = 'manager') AND (ca.end_date IS NULL OR r.start_date <= ca.end_date)))
        AND r.end_date >= ca.start_date
        AND NOT EXISTS (
          SELECT 1 FROM rotation_audit a
           WHERE a.rotation_id = r.id
             AND a.actor_id IS DISTINCT FROM '00000000-0000-0000-0000-000000000031'::uuid
             AND (a.created_at >= (LEAST(ca.end_date, (target.manager_access_paused_at AT TIME ZONE 'UTC')::date - 1) + 1)::timestamp AT TIME ZONE 'UTC') IS NOT FALSE)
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
