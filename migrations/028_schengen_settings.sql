-- 028: private Schengen settings (nationality, permit, visa and trips).
--
-- Partners can read profiles.settings, so these can't be stored there. Only the owner can use
-- this table. Don't add access for partners or managers, or add it to live updates.
--
-- The crew app needs this table before its Schengen release. It doesn't depend on 021 to 027.
SET LOCAL lock_timeout = '800ms';

CREATE TABLE public.schengen_settings (
  user_id  uuid    PRIMARY KEY REFERENCES auth.users(id) ON DELETE CASCADE,
  settings jsonb   NOT NULL CHECK (jsonb_typeof(settings) = 'object'),
  -- Goes up by 1 with each save. The app only saves over the version it read, so two devices
  -- can't overwrite each other's changes.
  version  integer NOT NULL DEFAULT 1
);

ALTER TABLE public.schengen_settings ENABLE ROW LEVEL SECURITY;

-- Supabase gives its API roles access to new tables. Reset All saves the default settings,
-- so the app never needs to delete a row.
REVOKE ALL ON public.schengen_settings FROM PUBLIC, anon, authenticated, service_role;
GRANT SELECT, INSERT, UPDATE ON public.schengen_settings TO authenticated;

CREATE POLICY "Only the owner can use their Schengen settings" ON public.schengen_settings
  FOR ALL TO authenticated
  USING (user_id = (SELECT auth.uid()))
  WITH CHECK (user_id = (SELECT auth.uid()));
