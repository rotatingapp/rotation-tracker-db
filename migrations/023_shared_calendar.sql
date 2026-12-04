-- 023: one function for the shared calendar page.
--
-- Returns only what the page shows, and only for the right token. Adds a function and changes
-- nothing else, so it's safe with the current apps. Release it before the crew share page
-- that uses it.
--
-- Returns NULL if the token doesn't match. It never returns IDs, notes, locations, timezones,
-- projected rows, the token or any other settings. Rows are ordered by created_at, then ID,
-- because order decides what shows first on a day with more than one. The order of rows saved
-- in one request isn't kept.
CREATE FUNCTION public.get_shared_calendar(p_token text)
RETURNS jsonb
LANGUAGE sql
STABLE
SECURITY DEFINER
SET search_path = ''
AS $$
  SELECT jsonb_build_object(
    'share_label', s.share_label,
    'settings', CASE WHEN jsonb_typeof(p.settings) = 'object' THEN
      (SELECT COALESCE(jsonb_object_agg(e.key, e.value), '{}'::jsonb)
         FROM jsonb_each(p.settings) e
        WHERE e.key IN ('projectionDaysOn', 'projectionDaysOff', 'projectionStartDate',
                        'projectionStartState', 'projectionCrew', 'projectionCycles',
                        'seafarerName', 'perCrewColors', 'darkMode', 'weekStart')
          -- The page only shows the name when there's no label.
          AND (e.key <> 'seafarerName' OR s.share_label IS NULL))
      ||
      CASE WHEN jsonb_typeof(p.settings -> 'labels') = 'object' THEN
        jsonb_build_object('labels',
          (SELECT COALESCE(jsonb_object_agg(l.key, l.value), '{}'::jsonb)
             FROM jsonb_each(p.settings -> 'labels') l
            WHERE l.key IN ('onboard', 'off')))
      ELSE '{}'::jsonb END
    END,
    'rotations', COALESCE(
      (SELECT jsonb_agg(jsonb_build_object(
                'start_date', r.start_date,
                'end_date', r.end_date,
                'crew_member', r.crew_member,
                'rotation_type', r.rotation_type
              ) ORDER BY r.created_at, r.id)
         FROM public.rotations r
        WHERE r.user_id = s.user_id AND r.is_projected = false),
      '[]'::jsonb)
  )
  FROM public.share_links s
  LEFT JOIN public.profiles p ON p.id = s.user_id
  WHERE s.token = p_token AND p_token <> '';
$$;

-- Anyone with the link can open the page without an account, so anon needs this.
REVOKE ALL ON FUNCTION public.get_shared_calendar(text) FROM PUBLIC, anon, authenticated, service_role;
GRANT EXECUTE ON FUNCTION public.get_shared_calendar(text) TO anon, authenticated, service_role;
