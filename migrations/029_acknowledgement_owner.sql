-- 029: An acknowledgement always belongs to one of the user's own rotations.
--
-- Changing an acknowledgement now checks that the rotation is the user's own, as adding
-- one already did (020).
--
-- Run as one transaction.

SET LOCAL lock_timeout = '800ms';

ALTER POLICY "Users can update own rotation acks" ON public.rotation_acks
  WITH CHECK (
    (user_id = (SELECT auth.uid()))
    AND EXISTS (
      SELECT 1 FROM public.rotations r
      WHERE r.id = rotation_id AND r.user_id = (SELECT auth.uid())
    )
  );
