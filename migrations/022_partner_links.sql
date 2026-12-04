-- 022: partner links are only made and joined through the link-code functions.
--
-- The apps also end them that way. Someone who made a link can still delete their own row,
-- as before, which ends it for both people.
-- Both apps already use only these functions, so no app change is needed. Each person can
-- have one partner. The functions lock the people involved in a fixed order, so two requests
-- at the same time can't both pass the check.
--
-- Codes that haven't been used are cancelled; people make a new one. Accepted links between
-- two people are kept.

-- ── 1. No direct writes ─────────────────────────────────────────────────────
-- Run this file as one transaction. The lock waits for writes in progress, so the clean-up
-- below sees them. If it times out, nothing has changed: check that, then run it again.
SET LOCAL lock_timeout = '800ms';
DO $$ BEGIN LOCK TABLE public.partnerships IN ACCESS EXCLUSIVE MODE; END $$;

DROP POLICY IF EXISTS "Users can create invitations" ON public.partnerships;
DROP POLICY IF EXISTS "Both parties can update" ON public.partnerships;
REVOKE INSERT, UPDATE ON public.partnerships FROM PUBLIC, anon, authenticated;

-- Only the two people in a link can see it. Neither app uses invitee_email.
DROP POLICY IF EXISTS "Partnership parties can view" ON public.partnerships;
CREATE POLICY "Partnership parties can view" ON public.partnerships
  FOR SELECT TO authenticated
  USING ((SELECT auth.uid()) IN (inviter_id, invitee_id));

-- ── 2. Functions ────────────────────────────────────────────────────────────
-- Holds a lock on each person until the transaction ends. The lock numbers are sorted, so two
-- requests for the same people can't deadlock.
CREATE FUNCTION public.lock_partner_users(p_a uuid, p_b uuid)
RETURNS void
LANGUAGE plpgsql
SET search_path = ''
AS $$
DECLARE
  v_a bigint := pg_catalog.hashtextextended('partner:' || p_a::text, 0);
  v_b bigint := pg_catalog.hashtextextended('partner:' || p_b::text, 0);
BEGIN
  PERFORM pg_catalog.pg_advisory_xact_lock(LEAST(v_a, v_b));
  PERFORM pg_catalog.pg_advisory_xact_lock(GREATEST(v_a, v_b));
END;
$$;

CREATE OR REPLACE FUNCTION public.create_link_code()
RETURNS text
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public
AS $$
DECLARE
  v_me uuid := auth.uid();
  new_code TEXT;
  chars TEXT := 'ABCDEFGHJKLMNPQRSTUVWXYZ23456789';
  max_attempts INTEGER := 10;
  attempt INTEGER := 0;
BEGIN
  IF v_me IS NULL THEN
    RAISE EXCEPTION 'Not authenticated';
  END IF;
  PERFORM public.lock_partner_users(v_me, v_me);

  -- A link with nobody on the other side (their account was deleted) has ended.
  UPDATE partnerships
  SET status = 'cancelled', link_code = NULL
  WHERE status = 'accepted' AND invitee_id IS NULL AND inviter_id = v_me;

  IF EXISTS (
    SELECT 1 FROM partnerships
    WHERE status = 'accepted' AND v_me IN (inviter_id, invitee_id)
  ) THEN
    RAISE EXCEPTION 'User already has an active partnership';
  END IF;

  DELETE FROM partnerships
  WHERE inviter_id = v_me
    AND status IN ('pending', 'cancelled', 'declined', 'email_failed')
    AND (invitee_email IS NULL OR invitee_email = '');

  LOOP
    new_code := '';
    FOR i IN 1..6 LOOP
      new_code := new_code || substr(chars, floor(random() * length(chars) + 1)::int, 1);
    END LOOP;

    BEGIN
      INSERT INTO partnerships (inviter_id, invitee_email, link_code, status)
      VALUES (v_me, NULL, new_code, 'pending');
      RETURN new_code;
    EXCEPTION WHEN unique_violation THEN
      attempt := attempt + 1;
      IF attempt >= max_attempts THEN
        RAISE EXCEPTION 'Failed to generate unique link code after % attempts', max_attempts;
      END IF;
    END;
  END LOOP;
END;
$$;

CREATE OR REPLACE FUNCTION public.accept_link_code(code text)
RETURNS uuid
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public
AS $$
DECLARE
  v_me uuid := auth.uid();
  v_code text := upper(code);
  v_id uuid;
  v_inviter uuid;
BEGIN
  IF v_me IS NULL THEN
    RAISE EXCEPTION 'Not authenticated';
  END IF;

  SELECT p.id, p.inviter_id INTO v_id, v_inviter
  FROM partnerships p
  WHERE p.link_code = v_code AND p.status = 'pending';

  -- Without a matching code, only the caller is locked. Their own partner is still checked
  -- first, so the error messages stay in the same order as before.
  PERFORM public.lock_partner_users(v_me, COALESCE(v_inviter, v_me));

  -- As in create_link_code. This is undone if anything below fails.
  UPDATE partnerships
  SET status = 'cancelled', link_code = NULL
  WHERE status = 'accepted' AND invitee_id IS NULL AND inviter_id IN (v_me, v_inviter);

  IF EXISTS (
    SELECT 1 FROM partnerships
    WHERE status = 'accepted' AND v_me IN (inviter_id, invitee_id)
  ) THEN
    RAISE EXCEPTION 'You already have an active partnership. Dissolve it first.';
  END IF;
  IF v_id IS NULL THEN
    RAISE EXCEPTION 'Invalid or expired link code';
  END IF;
  IF v_inviter = v_me THEN
    RAISE EXCEPTION 'Cannot use your own link code';
  END IF;
  -- Same message as a wrong code, so it doesn't reveal whether the other person has a partner.
  IF EXISTS (
    SELECT 1 FROM partnerships
    WHERE status = 'accepted' AND v_inviter IN (inviter_id, invitee_id)
  ) THEN
    RAISE EXCEPTION 'Invalid or expired link code';
  END IF;

  -- The code may have been used or replaced while this waited for the locks.
  UPDATE partnerships
  SET invitee_id = v_me, status = 'accepted', link_code = NULL
  WHERE id = v_id AND inviter_id = v_inviter AND link_code = v_code AND status = 'pending';
  IF NOT FOUND THEN
    RAISE EXCEPTION 'Invalid or expired link code';
  END IF;

  UPDATE partnerships
  SET status = 'cancelled', link_code = NULL
  WHERE status = 'pending' AND inviter_id IN (v_me, v_inviter);

  RETURN v_inviter;
END;
$$;

CREATE OR REPLACE FUNCTION public.dissolve_partnership()
RETURNS void
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public
AS $$
DECLARE
  v_me uuid := auth.uid();
BEGIN
  IF v_me IS NULL THEN
    RAISE EXCEPTION 'Not authenticated';
  END IF;
  PERFORM public.lock_partner_users(v_me, v_me);

  UPDATE partnerships
  SET status = 'cancelled', link_code = NULL
  WHERE status = 'accepted' AND v_me IN (inviter_id, invitee_id);
  IF NOT FOUND THEN
    RAISE EXCEPTION 'No active partnership found';
  END IF;

  UPDATE partnerships
  SET status = 'cancelled', link_code = NULL
  WHERE status = 'pending' AND inviter_id = v_me;
END;
$$;

REVOKE ALL ON FUNCTION public.lock_partner_users(uuid, uuid) FROM PUBLIC, anon, authenticated, service_role;
REVOKE ALL ON FUNCTION public.create_link_code()     FROM PUBLIC, anon, authenticated, service_role;
REVOKE ALL ON FUNCTION public.accept_link_code(text) FROM PUBLIC, anon, authenticated, service_role;
REVOKE ALL ON FUNCTION public.dissolve_partnership() FROM PUBLIC, anon, authenticated, service_role;
GRANT EXECUTE ON FUNCTION public.create_link_code()     TO authenticated, service_role;
GRANT EXECUTE ON FUNCTION public.accept_link_code(text) TO authenticated, service_role;
GRANT EXECUTE ON FUNCTION public.dissolve_partnership() TO authenticated, service_role;

-- ── 3. Clean up ─────────────────────────────────────────────────────────────
-- Cancel everything except accepted links between two people, and clear codes and emails.
UPDATE public.partnerships
SET status = 'cancelled'
WHERE status <> 'cancelled' AND (status <> 'accepted' OR invitee_id IS NULL);
UPDATE public.partnerships
SET link_code = NULL, invitee_email = NULL
WHERE link_code IS NOT NULL OR invitee_email IS NOT NULL;
