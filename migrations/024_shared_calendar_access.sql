-- 024: the shared calendar is only available through get_shared_calendar (023).
--
-- Only release this once the crew share page using 023 is live. Share links won't open on an
-- older page. If the page breaks after this, fix it forward.
DO $$
BEGIN
  IF to_regprocedure('public.get_shared_calendar(text)') IS NULL THEN
    RAISE EXCEPTION 'Apply 023 and release the crew share page first';
  END IF;
END;
$$;

-- Run this file as one transaction. If it times out or deadlocks with a page being opened,
-- nothing has changed: check that, then run it again.
SET LOCAL lock_timeout = '800ms';

-- A request with no login now gets an error instead of an empty list. The crew app would treat
-- an empty list as "nothing on the server" and could later upload old copies.
REVOKE SELECT ON public.rotations, public.profiles, public.share_links FROM PUBLIC, anon;

DROP POLICY IF EXISTS "Public read rotations via share link" ON public.rotations;
DROP POLICY IF EXISTS "Public read profiles via share link" ON public.profiles;

-- Owners manage their own link. Managers need it for "View as crew".
DROP POLICY IF EXISTS "Anyone can read share links" ON public.share_links;
CREATE POLICY "Owners and managers can view share links" ON public.share_links
  FOR SELECT TO authenticated
  USING ((user_id = (SELECT auth.uid())) OR is_manager_of_user(user_id));
