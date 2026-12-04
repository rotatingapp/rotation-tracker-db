-- 026: only the invited person can accept an invite.
--
-- Release this after the crew app with the invite prompt is live, or new crew won't have a
-- way to accept. Afterwards, don't bring back automatic acceptance. Existing accepted
-- members stay accepted. Management can still add someone who has an account, but they're
-- now pending until they accept. Until then, its roster doesn't offer 'Assign role', so
-- choose a position when adding them.
DO $$
BEGIN
  IF to_regprocedure('public.respond_to_org_invite(uuid,uuid,boolean)') IS NULL THEN
    RAISE EXCEPTION 'Apply 025 first';
  END IF;
END;
$$;

-- Run this file as one transaction. If it times out or deadlocks, nothing has changed: check
-- that, then run it again. A deadlock could stop a request from an app instead.
SET LOCAL lock_timeout = '800ms';

-- ── Who can add memberships ─────────────────────────────────────────────────
DROP POLICY "Managers and org creators can insert org memberships" ON public.org_memberships;
CREATE POLICY "Managers and new org creators can insert org memberships" ON public.org_memberships
  FOR INSERT TO authenticated
  WITH CHECK (
    public.is_org_manager(org_id)
    OR (user_id = (SELECT auth.uid()) AND role = 'manager' AND public.can_bootstrap_org(org_id))
  );

-- ── New memberships start as pending ────────────────────────────────────────
-- Same as 025, plus the acceptance rule. Still SECURITY INVOKER and VOLATILE on purpose.
CREATE OR REPLACE FUNCTION public.set_membership_details()
RETURNS trigger
LANGUAGE plpgsql
VOLATILE
SET search_path = ''
AS $$
DECLARE
  v_new_creator boolean;
BEGIN
  IF current_user NOT IN ('anon', 'authenticated') THEN
    RETURN NEW;
  END IF;

  v_new_creator := (NEW.user_id = auth.uid() AND NEW.role = 'manager'
                    AND public.can_bootstrap_org(NEW.org_id)) IS TRUE;
  IF NOT v_new_creator
     AND (NEW.user_id IS NOT DISTINCT FROM auth.uid() OR NEW.role IS DISTINCT FROM 'crew') THEN
    RAISE EXCEPTION 'You can only invite other people, as crew' USING ERRCODE = '42501';
  END IF;
  -- The policy checks this too, but only as things were when the request started.
  IF NOT v_new_creator AND public.is_org_manager(NEW.org_id) IS NOT TRUE THEN
    RAISE EXCEPTION 'Only a manager can invite people' USING ERRCODE = '42501';
  END IF;

  IF NOT v_new_creator THEN
    NEW.accepted_at := NULL;
  END IF;

  NEW.id := gen_random_uuid();
  NEW.created_at := now();
  NEW.invited_by := auth.uid();
  NEW.invite_version := gen_random_uuid();
  NEW.inviter_verified := true;
  RETURN NEW;
END;
$$;

-- The trigger on auth.users stays where it is; its function now does nothing.
CREATE OR REPLACE FUNCTION public.auto_accept_org_invite()
RETURNS trigger
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = ''
AS $$
BEGIN
  RETURN NEW;
END;
$$;

-- ── Crew only see what belongs to organisations they've accepted ────────────
-- SECURITY DEFINER so the check doesn't depend on which vessels the caller can read.
CREATE FUNCTION public.has_accepted_position_org(p_position_id uuid)
RETURNS boolean
LANGUAGE sql
STABLE
SECURITY DEFINER
SET search_path = ''
AS $$
  SELECT EXISTS (
    SELECT 1
      FROM public.crew_positions cp
      JOIN public.vessels v ON v.id = cp.vessel_id
      JOIN public.org_memberships m ON m.org_id = v.org_id
     WHERE cp.id = p_position_id
       AND m.user_id = (SELECT auth.uid())
       AND m.accepted_at IS NOT NULL);
$$;

REVOKE ALL ON FUNCTION public.has_accepted_position_org(uuid) FROM PUBLIC, anon, authenticated, service_role;
GRANT EXECUTE ON FUNCTION public.has_accepted_position_org(uuid) TO authenticated;

DROP POLICY "Users and managers can view crew assignments" ON public.crew_assignments;
CREATE POLICY "Accepted users and managers can view crew assignments" ON public.crew_assignments
  FOR SELECT TO authenticated
  USING (
    (user_id = (SELECT auth.uid()) AND public.has_accepted_position_org(position_id))
    OR position_id IN (
      SELECT cp.id
        FROM public.crew_positions cp
        JOIN public.vessels v ON v.id = cp.vessel_id
        JOIN public.org_memberships om ON om.org_id = v.org_id
       WHERE om.user_id = (SELECT auth.uid())
         AND om.role IN ('manager', 'vessel_admin')
         AND om.accepted_at IS NOT NULL)
  );

DROP POLICY "Crew and managers can view org events" ON public.org_events;
CREATE POLICY "Accepted crew and managers can view org events" ON public.org_events
  FOR SELECT TO authenticated
  USING (
    vessel_id IN (
      SELECT cp.vessel_id
        FROM public.crew_positions cp
        JOIN public.crew_assignments ca ON ca.position_id = cp.id
       WHERE ca.user_id = (SELECT auth.uid())
         AND (ca.end_date IS NULL OR ca.end_date >= CURRENT_DATE)
         AND public.has_accepted_position_org(cp.id))
    OR vessel_id IN (
      SELECT v.id
        FROM public.vessels v
        JOIN public.org_memberships om ON om.org_id = v.org_id
       WHERE om.user_id = (SELECT auth.uid())
         AND om.role IN ('manager', 'vessel_admin')
         AND om.accepted_at IS NOT NULL)
  );
