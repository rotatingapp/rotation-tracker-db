-- 025: let people answer their own organisation invites.
--
-- Adds what the crew app's invite prompt needs, and makes the database responsible for
-- each invite's details. Acceptance itself changes in 026. Safe with the current apps:
-- neither updates org_memberships or changes who created an organisation, and people only
-- add themselves when they create one. Everyone else is invited as crew. The only
-- assignment field the apps update is end_date.

-- Run this file as one transaction. If it times out or deadlocks, nothing has changed: check
-- that, then run it again. A deadlock could stop a request from an app instead.
SET LOCAL lock_timeout = '800ms';

-- ── Setting up a new organisation ───────────────────────────────────────────
-- True only for the creator of an organisation that has no members now.
CREATE FUNCTION public.can_bootstrap_org(p_org_id uuid)
RETURNS boolean
LANGUAGE sql
STABLE
SECURITY DEFINER
SET search_path = ''
AS $$
  SELECT EXISTS (
           SELECT 1 FROM public.organizations o
            WHERE o.id = p_org_id AND o.created_by = (SELECT auth.uid()))
     AND NOT EXISTS (
           SELECT 1 FROM public.org_memberships m WHERE m.org_id = p_org_id);
$$;

REVOKE ALL ON FUNCTION public.can_bootstrap_org(uuid) FROM PUBLIC, anon, authenticated, service_role;
GRANT EXECUTE ON FUNCTION public.can_bootstrap_org(uuid) TO authenticated;

-- ── Invite details the database controls ────────────────────────────────────
-- invite_version: the exact invite a person saw, so an answer can't apply to another one.
--   It fixes the person, organisation, role and sender, but not names, which can change.
-- inviter_verified: true only if the database recorded invited_by itself. Older rows stay false.
ALTER TABLE public.org_memberships
  ADD COLUMN invite_version uuid NOT NULL DEFAULT gen_random_uuid(),
  ADD COLUMN inviter_verified boolean NOT NULL DEFAULT false;

-- SECURITY INVOKER on purpose: current_user must be the role making the request.
-- People can only add themselves as the creator of an empty organisation, so a removed manager
-- can't use a request that was already running to get back in.
-- VOLATILE on purpose: can_bootstrap_org and is_org_manager must see current members, not
-- those from when the request started. Otherwise a creator could start a request while the organisation is empty,
-- then use it to get back in after being removed.
CREATE FUNCTION public.set_membership_details()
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

  NEW.id := gen_random_uuid();
  NEW.created_at := now();
  NEW.invited_by := auth.uid();
  NEW.invite_version := gen_random_uuid();
  NEW.inviter_verified := true;
  RETURN NEW;
END;
$$;

REVOKE ALL ON FUNCTION public.set_membership_details() FROM PUBLIC, anon, authenticated, service_role;

CREATE TRIGGER set_membership_details
  BEFORE INSERT ON public.org_memberships
  FOR EACH ROW EXECUTE FUNCTION public.set_membership_details();

-- ── Who created an organisation can't be changed ────────────────────────────
-- It decides who can set up an organisation with no members. SECURITY INVOKER as above.
CREATE FUNCTION public.keep_org_creator()
RETURNS trigger
LANGUAGE plpgsql
SET search_path = ''
AS $$
BEGIN
  IF current_user IN ('anon', 'authenticated') THEN
    RAISE EXCEPTION 'The creator of an organisation cannot be changed' USING ERRCODE = '42501';
  END IF;
  RETURN NEW;
END;
$$;

REVOKE ALL ON FUNCTION public.keep_org_creator() FROM PUBLIC, anon, authenticated, service_role;

CREATE TRIGGER keep_org_creator
  BEFORE UPDATE ON public.organizations
  FOR EACH ROW WHEN (NEW.created_by IS DISTINCT FROM OLD.created_by)
  EXECUTE FUNCTION public.keep_org_creator();

-- ── Direct updates ──────────────────────────────────────────────────────────
DROP POLICY "Managers can update org memberships" ON public.org_memberships;
REVOKE UPDATE ON public.org_memberships FROM PUBLIC, anon, authenticated;

-- To change the person, position or start date, end the assignment and add a new one.
REVOKE UPDATE ON public.crew_assignments FROM PUBLIC, anon, authenticated;
GRANT UPDATE (end_date) ON public.crew_assignments TO authenticated;

-- ── Leaving an organisation ends the person's assignments there ─────────────
-- Covers declining an invite, withdrawing one and removing a member.
--
-- When someone who had accepted is removed, their roles in that organisation are also kept
-- here, up to the day before removal, so 030 can show managers their past schedule. Nothing
-- is kept for someone who never accepted. Only this trigger writes it: nobody can read or
-- change it directly, and moving the role's end date or its vessel doesn't change it.
CREATE TABLE public.removed_crew_history (
  assignment_id uuid PRIMARY KEY REFERENCES public.crew_assignments(id) ON DELETE CASCADE,
  org_id uuid NOT NULL REFERENCES public.organizations(id) ON DELETE CASCADE,
  until date NOT NULL
);
ALTER TABLE public.removed_crew_history ENABLE ROW LEVEL SECURITY;
REVOKE ALL ON public.removed_crew_history FROM PUBLIC, anon, authenticated, service_role;

CREATE FUNCTION public.end_assignments_after_membership()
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
    ON CONFLICT (assignment_id) DO UPDATE
      SET until = GREATEST(public.removed_crew_history.until, EXCLUDED.until)
      WHERE public.removed_crew_history.org_id = EXCLUDED.org_id;
  END IF;

  RETURN NULL;
END;
$$;

REVOKE ALL ON FUNCTION public.end_assignments_after_membership() FROM PUBLIC, anon, authenticated, service_role;

CREATE TRIGGER end_assignments_after_membership
  AFTER DELETE ON public.org_memberships
  FOR EACH ROW EXECUTE FUNCTION public.end_assignments_after_membership();

-- ── What the crew app calls ─────────────────────────────────────────────────
-- The caller's own unanswered invites. The organisation and vessel names are whatever the
-- manager typed. The inviter only appears if the database recorded who it was, and their
-- email only if it's confirmed. Names are cut to 100 characters, and each recorded inviter
-- gets one place (their oldest invite), so one sender can't bury the others. Older invites
-- don't share a place, because their sender isn't proven.
CREATE FUNCTION public.list_my_org_invites()
RETURNS TABLE (
  membership_id uuid,
  invite_version uuid,
  org_name text,
  vessel_name text,
  role text,
  inviter_name text,
  inviter_email text,
  invited_at timestamptz
)
LANGUAGE sql
STABLE
SECURITY DEFINER
SET search_path = ''
AS $$
  SELECT m.id, m.invite_version, left(o.name, 100),
         (SELECT left(v.name, 100) FROM public.vessels v
           WHERE v.org_id = m.org_id ORDER BY v.created_at, v.id LIMIT 1),
         m.role,
         CASE WHEN m.inviter_verified THEN left(p.display_name, 100) END,
         CASE WHEN m.inviter_verified AND u.email_confirmed_at IS NOT NULL THEN u.email::text END,
         m.created_at
    FROM (SELECT pending.*, row_number() OVER (
                   PARTITION BY pending.inviter_verified, coalesce(
                     CASE WHEN pending.inviter_verified THEN pending.invited_by END, pending.id)
                   ORDER BY pending.created_at, pending.id) AS place
            FROM public.org_memberships pending
           WHERE pending.user_id = (SELECT auth.uid()) AND pending.accepted_at IS NULL) m
    JOIN public.organizations o ON o.id = m.org_id
    LEFT JOIN public.profiles p ON p.id = m.invited_by
    LEFT JOIN auth.users u ON u.id = m.invited_by
   WHERE m.place = 1
   ORDER BY m.created_at, m.id;
$$;

-- Answers one invite: the caller's own, unanswered, and exactly the version they saw.
-- Declining deletes it, which also ends their assignments there.
-- If the caller has already accepted that version, either answer changes nothing and returns
-- 'accepted'. So if a reply gets lost, they can ask again and find out they've joined.
CREATE FUNCTION public.respond_to_org_invite(
  p_membership_id uuid,
  p_invite_version uuid,
  p_accept boolean
)
RETURNS text
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = ''
AS $$
DECLARE
  v_user uuid := auth.uid();
BEGIN
  IF p_accept THEN
    UPDATE public.org_memberships m
       SET accepted_at = now()
     WHERE m.id = p_membership_id AND m.invite_version = p_invite_version
       AND m.user_id = v_user AND m.accepted_at IS NULL;
    IF FOUND THEN RETURN 'accepted'; END IF;
  ELSIF NOT p_accept THEN
    DELETE FROM public.org_memberships m
     WHERE m.id = p_membership_id AND m.invite_version = p_invite_version
       AND m.user_id = v_user AND m.accepted_at IS NULL;
    IF FOUND THEN RETURN 'declined'; END IF;
  END IF;

  IF p_accept IS NOT NULL AND EXISTS (
       SELECT 1 FROM public.org_memberships m
        WHERE m.id = p_membership_id AND m.invite_version = p_invite_version
          AND m.user_id = v_user AND m.accepted_at IS NOT NULL) THEN
    RETURN 'accepted';
  END IF;

  RETURN 'unavailable';
END;
$$;

REVOKE ALL ON FUNCTION public.list_my_org_invites() FROM PUBLIC, anon, authenticated, service_role;
REVOKE ALL ON FUNCTION public.respond_to_org_invite(uuid, uuid, boolean) FROM PUBLIC, anon, authenticated, service_role;
GRANT EXECUTE ON FUNCTION public.list_my_org_invites() TO authenticated;
GRANT EXECUTE ON FUNCTION public.respond_to_org_invite(uuid, uuid, boolean) TO authenticated;
