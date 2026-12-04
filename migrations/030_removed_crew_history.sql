-- 030: managers keep seeing the past schedule of someone they removed.
--
-- 027 shows a manager only people who have accepted in the organisation, so removing someone
-- also hid every rotation from their time aboard. Since 025, removing someone who had
-- accepted keeps each of their roles there, up to the day before removal. The vessel
-- schedule now shows those rotations, using the rule 027 already uses for ended roles: only
-- rotations that overlap the role and were last written by that day, cut off at that day.
-- Nothing written later, and no other access: managers still can't read their notes, change
-- their schedule or see anything new.
--
-- Nothing is filled in for people removed before 025, because their removal date and
-- whether they'd accepted aren't recorded. Check there are none before applying 025.
--
-- Needs 027. Safe to run again. Run as one transaction.
DO $$
BEGIN
  IF to_regprocedure('public.can_assign(uuid,uuid)') IS NULL THEN
    RAISE EXCEPTION '030 needs 027: apply that first';
  END IF;
END;
$$;

SET LOCAL lock_timeout = '800ms';

-- ── The vessel schedule ─────────────────────────────────────────────────────
-- Same as 027, plus kept roles from the same organisation. A kept role shows rotations that
-- overlap it, up to the day before removal (or the role's own end, if a manager moved it
-- earlier), that were last written by then. They're cut off at their last kept day in the
-- organisation, so the person never shows as aboard after removal, and a stay across two
-- roles keeps its real end.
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
             AND (a.created_at >= (LEAST(kept.until, ca.end_date) + 1)::timestamp AT TIME ZONE 'UTC') IS NOT FALSE)
      )
    )
  ORDER BY cp.sort_order, r.start_date;
END;
$function$;
