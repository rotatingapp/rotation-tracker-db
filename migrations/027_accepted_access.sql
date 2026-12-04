-- 027: managers only get access to people who have accepted.
--
-- Managers now need the person to have accepted the invite in the role's organisation before
-- they can read or change their rotations.
--
-- This needs 021, 026 and the management app that checks who has accepted. Without 021,
-- accepting during a save could make the old app's Undo delete that person's schedule.
-- Afterwards, don't bring back the old save code.
--
-- CREATE OR REPLACE keeps each existing function's grants. That includes is_manager_of_user,
-- which anon must still be able to run.
DO $$
BEGIN
  IF to_regprocedure('public.manager_apply_rotation_batch(jsonb,uuid[],boolean)') IS NULL THEN
    RAISE EXCEPTION '027 needs 021: apply that and release the app that uses it first';
  END IF;
  IF to_regprocedure('public.has_accepted_position_org(uuid)') IS NULL THEN
    RAISE EXCEPTION '027 needs 026: apply that first';
  END IF;
END;
$$;

-- Run this file as one transaction. If it times out or deadlocks, nothing has changed: check
-- that, then run it again. A deadlock could stop a request from an app instead.
SET LOCAL lock_timeout = '800ms';

-- ── Who a manager can access ────────────────────────────────────────────────
-- Same as 009, plus the person must have accepted in the same organisation.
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
  ) INTO result;
  RETURN result;
END;
$$;

-- ── Who can be given a role ─────────────────────────────────────────────────
-- Pending people can be given a role, but it gives managers no access until they accept.
-- Only the position's managers can get true, so nobody else can check who's a member.
CREATE FUNCTION public.can_assign(p_position_id uuid, p_user_id uuid)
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
      JOIN public.org_memberships target ON target.org_id = v.org_id
     WHERE cp.id = p_position_id
       AND m.user_id = (SELECT auth.uid())
       AND m.role IN ('manager', 'vessel_admin')
       AND m.accepted_at IS NOT NULL
       AND target.user_id = p_user_id);
$$;

REVOKE ALL ON FUNCTION public.can_assign(uuid, uuid) FROM PUBLIC, anon, authenticated, service_role;
GRANT EXECUTE ON FUNCTION public.can_assign(uuid, uuid) TO authenticated;

DROP POLICY "Managers can insert crew assignments" ON public.crew_assignments;
CREATE POLICY "Managers can assign members of their organisation" ON public.crew_assignments
  FOR INSERT TO authenticated
  WITH CHECK (public.can_assign(position_id, user_id));

-- ── The vessel schedule ─────────────────────────────────────────────────────
-- Same as 014, but only for managers and vessel admins, and only with accepted people.
--
-- Once a role has ended, it only shows rotations that overlap the role and were last
-- written by its final day, in UTC. The audit log decides that, because devices choose the
-- rotation's created_at and can upload an old date later.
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
    r.end_date,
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
  JOIN org_memberships target ON target.org_id = v.org_id AND target.user_id = r.user_id
  WHERE cp.vessel_id = p_vessel_id
    AND (ca.end_date IS NULL OR ca.end_date >= p_start_date)
    AND ca.start_date <= p_end_date
    AND r.end_date >= p_start_date
    AND r.start_date <= p_end_date
    AND r.is_projected = false
    AND target.accepted_at IS NOT NULL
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
  ORDER BY cp.sort_order, r.start_date;
END;
$function$;

-- ── Partner checks ──────────────────────────────────────────────────────────
-- Both are private: only the save and Undo functions below use them.
--
-- The partner position for someone's role, if the caller manages the role's organisation
-- and the person has accepted there. If they have several roles, it's always the earliest.
CREATE FUNCTION public.managed_rotation_pair(p_user_id uuid)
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
   ORDER BY ca.start_date, ca.id
   LIMIT 1;
$$;

-- Onboard rotations on these days for people in a position, following the same rules. A
-- manager can pair a position with one in another organisation, so this checks the
-- partner position's organisation too. Managers can't see projections, so they don't count.
CREATE FUNCTION public.managed_onboard_rotations(p_position_id uuid, p_start_date date, p_end_date date)
RETURNS TABLE(rotation_id uuid)
LANGUAGE sql
STABLE
SECURITY DEFINER
SET search_path = ''
AS $$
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
     AND r.rotation_type = 'onboard'
     AND r.is_projected IS NOT TRUE
     AND NOT (r.end_date < p_start_date OR r.start_date > p_end_date);
$$;

REVOKE ALL ON FUNCTION public.managed_rotation_pair(uuid) FROM PUBLIC, anon, authenticated, service_role;
REVOKE ALL ON FUNCTION public.managed_onboard_rotations(uuid, date, date) FROM PUBLIC, anon, authenticated, service_role;

-- ── Saves and Undo ──────────────────────────────────────────────────────────
-- Same as 009, 020 and 021, except that they use the partner checks above, and errors
-- never include a user ID. manager_upsert_rotation also raises RT409 and keeps the
-- acknowledgement if the rotation being edited is gone or belongs to someone else.
-- manager_apply_rotation_batch also uses a row's own requires_ack if it has one, so days
-- that haven't changed keep theirs.
CREATE OR REPLACE FUNCTION public.manager_delete_rotation(p_rotation_id UUID)
RETURNS VOID
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public
AS $$
DECLARE
  v_user_id UUID;
BEGIN
  -- Get rotation's owner
  SELECT user_id INTO v_user_id
  FROM rotations
  WHERE id = p_rotation_id;

  IF v_user_id IS NULL THEN
    RAISE EXCEPTION 'Rotation % not found', p_rotation_id;
  END IF;

  -- Validate caller is manager of the rotation's owner
  IF NOT is_manager_of_user(v_user_id) THEN
    RAISE EXCEPTION 'Not authorized: you don''t manage everyone involved';
  END IF;

  -- Delete the rotation (audit trigger fires automatically via migration 010)
  DELETE FROM rotations WHERE id = p_rotation_id;
END;
$$;

CREATE OR REPLACE FUNCTION public.manager_upsert_rotation(
  p_user_id       UUID,
  p_start_date    DATE,
  p_end_date      DATE,
  p_rotation_type TEXT,
  p_crew_member   TEXT,
  p_rotation_id   UUID    DEFAULT NULL,
  p_notes         TEXT    DEFAULT NULL,
  p_location      TEXT    DEFAULT NULL,
  p_requires_ack  BOOLEAN DEFAULT false
)
RETURNS UUID
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public
AS $$
DECLARE
  v_rotation_id       UUID;
  v_locked_overlap    UUID;
  v_rotation_pair_id  UUID;
  v_partner_overlap   UUID;
BEGIN
  -- Validate caller is manager of target user (P-02)
  IF NOT is_manager_of_user(p_user_id) THEN
    RAISE EXCEPTION 'Not authorized: you don''t manage everyone involved';
  END IF;

  -- P-01: Check for overlap with locked rotations (cannot overwrite locked rotations)
  SELECT id INTO v_locked_overlap
  FROM rotations
  WHERE user_id = p_user_id
    AND locked = true
    AND id != COALESCE(p_rotation_id, gen_random_uuid())
    AND NOT (end_date < p_start_date OR start_date > p_end_date)
  LIMIT 1;

  IF v_locked_overlap IS NOT NULL THEN
    RAISE EXCEPTION 'Overlaps locked rotation %', v_locked_overlap;
  END IF;

  -- P-05: Partner-pair onboard-overlap check (MROT-06)
  IF p_rotation_type = 'onboard' THEN
    v_rotation_pair_id := managed_rotation_pair(p_user_id);

    IF v_rotation_pair_id IS NOT NULL THEN
      SELECT o.rotation_id INTO v_partner_overlap
        FROM managed_onboard_rotations(v_rotation_pair_id, p_start_date, p_end_date) o
       LIMIT 1;

      IF v_partner_overlap IS NOT NULL THEN
        RAISE EXCEPTION 'Partner-pair overlap: partner is already onboard %–%', p_start_date, p_end_date;
      END IF;
    END IF;
  END IF;

  IF p_rotation_id IS NOT NULL THEN
    -- UPDATE existing rotation
    UPDATE rotations
    SET
      start_date    = p_start_date,
      end_date      = p_end_date,
      rotation_type = p_rotation_type,
      crew_member   = p_crew_member,
      notes         = p_notes,
      location      = p_location,
      requires_ack  = p_requires_ack,
      updated_at    = now()
    WHERE id = p_rotation_id
      AND user_id = p_user_id;

    IF NOT FOUND THEN
      RAISE EXCEPTION 'The schedule has changed: the rotation being edited no longer exists'
        USING ERRCODE = 'RT409';
    END IF;

    -- Content changed → any existing delivery/acknowledgement is stale.
    DELETE FROM rotation_acks WHERE rotation_id = p_rotation_id;

    v_rotation_id := p_rotation_id;
  ELSE
    -- INSERT new rotation with created_via = 'manager'
    INSERT INTO rotations (
      user_id, start_date, end_date, rotation_type, crew_member,
      notes, location, created_via, locked, requires_ack
    )
    VALUES (
      p_user_id, p_start_date, p_end_date, p_rotation_type, p_crew_member,
      p_notes, p_location, 'manager', false, p_requires_ack
    )
    RETURNING id INTO v_rotation_id;
  END IF;

  RETURN v_rotation_id;
END;
$$;

CREATE OR REPLACE FUNCTION public.manager_bulk_create_rotations(
  p_user_id      UUID,
  p_rotations    JSONB,
  p_requires_ack BOOLEAN DEFAULT false
)
RETURNS INTEGER
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public
AS $$
DECLARE
  v_row               JSONB;
  v_start_date        DATE;
  v_end_date          DATE;
  v_rotation_type     TEXT;
  v_count             INTEGER := 0;
  v_locked_overlap    UUID;
  v_rotation_pair_id  UUID;
  v_partner_overlap   UUID;
BEGIN
  -- Validate caller is manager of target user (P-02)
  IF NOT is_manager_of_user(p_user_id) THEN
    RAISE EXCEPTION 'Not authorized: you don''t manage everyone involved';
  END IF;

  -- P-05: Hoist position lookup once — rotation_pair_id is constant for the whole batch
  v_rotation_pair_id := managed_rotation_pair(p_user_id);

  -- P-03: Validate ALL rows BEFORE inserting any
  FOR v_row IN SELECT * FROM jsonb_array_elements(p_rotations)
  LOOP
    v_start_date    := (v_row->>'start_date')::DATE;
    v_end_date      := (v_row->>'end_date')::DATE;
    v_rotation_type := v_row->>'rotation_type';

    -- Validate date range
    IF v_end_date < v_start_date THEN
      RAISE EXCEPTION 'Invalid date range: start_date % > end_date %', v_start_date, v_end_date;
    END IF;

    -- P-01: Check overlap with existing locked rotations
    SELECT id INTO v_locked_overlap
    FROM rotations
    WHERE user_id = p_user_id
      AND locked = true
      AND NOT (end_date < v_start_date OR start_date > v_end_date)
    LIMIT 1;

    IF v_locked_overlap IS NOT NULL THEN
      RAISE EXCEPTION 'Row overlaps locked rotation %: start=% end=%',
        v_locked_overlap, v_start_date, v_end_date;
    END IF;

    -- P-05: Partner-pair onboard-overlap check for this row
    IF v_rotation_type = 'onboard' AND v_rotation_pair_id IS NOT NULL THEN
      SELECT o.rotation_id INTO v_partner_overlap
        FROM managed_onboard_rotations(v_rotation_pair_id, v_start_date, v_end_date) o
       LIMIT 1;

      IF v_partner_overlap IS NOT NULL THEN
        RAISE EXCEPTION 'Partner-pair overlap: partner is already onboard %–%', v_start_date, v_end_date;
      END IF;
    END IF;
  END LOOP;

  -- All validation passed — INSERT all rows in this single transaction (P-03)
  FOR v_row IN SELECT * FROM jsonb_array_elements(p_rotations)
  LOOP
    INSERT INTO rotations (
      user_id,
      start_date,
      end_date,
      rotation_type,
      crew_member,
      notes,
      location,
      created_via,
      locked,
      requires_ack
    )
    VALUES (
      p_user_id,
      (v_row->>'start_date')::DATE,
      (v_row->>'end_date')::DATE,
      v_row->>'rotation_type',
      v_row->>'crew_member',
      v_row->>'notes',
      v_row->>'location',
      'manager',
      false,
      p_requires_ack
    );

    v_count := v_count + 1;
  END LOOP;

  RETURN v_count;
END;
$$;

CREATE OR REPLACE FUNCTION public.manager_apply_rotation_batch(
  p_creates      JSONB,
  p_delete_ids   UUID[]  DEFAULT '{}',
  p_requires_ack BOOLEAN DEFAULT false
)
RETURNS JSONB
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public
AS $$
DECLARE
  v_batch_id         UUID := gen_random_uuid();
  v_delete_ids       UUID[];
  v_user_id          UUID;
  v_row              JSONB;
  v_start_date       DATE;
  v_end_date         DATE;
  v_rotation_type    TEXT;
  v_conflict         UUID;
  v_rotation_pair_id UUID;
  v_created          INTEGER := 0;
  v_deleted          INTEGER := 0;
BEGIN
  IF p_creates IS NULL OR jsonb_typeof(p_creates) <> 'array' THEN
    RAISE EXCEPTION 'p_creates must be a JSON array';
  END IF;

  v_delete_ids := ARRAY(SELECT DISTINCT d FROM unnest(p_delete_ids) d ORDER BY d);
  IF jsonb_array_length(p_creates) = 0 AND cardinality(v_delete_ids) = 0 THEN
    RAISE EXCEPTION 'Nothing to save';
  END IF;

  -- Lock the rows being replaced, in a fixed order, so nobody can lock or edit
  -- them between the checks below and the delete. Count the rows locked HERE. A
  -- later count could include a row that appeared after the permission check,
  -- which would then be deleted without anyone checking or locking it.
  PERFORM 1 FROM rotations WHERE id = ANY(v_delete_ids) ORDER BY id FOR UPDATE;
  GET DIAGNOSTICS v_deleted = ROW_COUNT;

  -- P-02: the caller must actively manage everyone involved. A missing user_id
  -- gives NULL, which must be refused too.
  FOR v_user_id IN
    SELECT (c->>'user_id')::uuid FROM jsonb_array_elements(p_creates) c
    UNION
    SELECT r.user_id FROM rotations r WHERE r.id = ANY(v_delete_ids)
  LOOP
    IF v_user_id IS NULL OR NOT is_manager_of_user(v_user_id) THEN
      RAISE EXCEPTION 'Not authorized: you don''t manage everyone involved';
    END IF;
  END LOOP;

  IF v_deleted <> cardinality(v_delete_ids) THEN
    RAISE EXCEPTION 'The schedule has changed: a rotation being replaced no longer exists'
      USING ERRCODE = 'RT409';
  END IF;

  SELECT id INTO v_conflict FROM rotations WHERE id = ANY(v_delete_ids) AND locked = true LIMIT 1;
  IF v_conflict IS NOT NULL THEN
    RAISE EXCEPTION 'Cannot replace locked rotation %', v_conflict;
  END IF;

  -- The audit trigger adds this to every row written from here until it's cleared
  PERFORM set_config('app.rotation_batch_id', v_batch_id::text, true);

  DELETE FROM rotations WHERE id = ANY(v_delete_ids);

  FOR v_row IN SELECT * FROM jsonb_array_elements(p_creates)
  LOOP
    v_user_id       := (v_row->>'user_id')::uuid;
    v_start_date    := (v_row->>'start_date')::date;
    v_end_date      := (v_row->>'end_date')::date;
    v_rotation_type := v_row->>'rotation_type';

    IF v_end_date < v_start_date THEN
      RAISE EXCEPTION 'Invalid date range: start_date % > end_date %', v_start_date, v_end_date;
    END IF;

    -- P-01: never overlap a locked rotation
    SELECT id INTO v_conflict
    FROM rotations
    WHERE user_id = v_user_id
      AND locked = true
      AND NOT (end_date < v_start_date OR start_date > v_end_date)
    LIMIT 1;

    IF v_conflict IS NOT NULL THEN
      RAISE EXCEPTION 'Row overlaps locked rotation %: start=% end=%',
        v_conflict, v_start_date, v_end_date;
    END IF;

    -- P-05: partners can't both be onboard
    IF v_rotation_type = 'onboard' THEN
      v_rotation_pair_id := managed_rotation_pair(v_user_id);

      IF v_rotation_pair_id IS NOT NULL THEN
        SELECT o.rotation_id INTO v_conflict
          FROM managed_onboard_rotations(v_rotation_pair_id, v_start_date, v_end_date) o
         LIMIT 1;

        IF v_conflict IS NOT NULL THEN
          RAISE EXCEPTION 'Partner-pair overlap: partner is already onboard %–%', v_start_date, v_end_date;
        END IF;
      END IF;
    END IF;

    INSERT INTO rotations (
      user_id, start_date, end_date, rotation_type, crew_member,
      notes, location, created_via, locked, requires_ack
    )
    VALUES (
      v_user_id, v_start_date, v_end_date, v_rotation_type, v_row->>'crew_member',
      v_row->>'notes', v_row->>'location', 'manager', false,
      COALESCE((v_row->>'requires_ack')::boolean, p_requires_ack, false)
    );
    v_created := v_created + 1;
  END LOOP;

  PERFORM set_config('app.rotation_batch_id', '', true);

  RETURN jsonb_build_object('batch_id', v_batch_id, 'created', v_created, 'deleted', v_deleted);
END;
$$;

CREATE OR REPLACE FUNCTION public.manager_undo_rotation_batch(p_batch_id UUID)
RETURNS VOID
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public
AS $$
DECLARE
  v_batch_seq        BIGINT;
  v_created_ids      UUID[];
  v_deleted_ids      UUID[];
  v_user_id          UUID;
  v_before           JSONB;
  v_order            BIGINT;
  v_old              rotations%ROWTYPE;
  v_rotation_pair_id UUID;
BEGIN
  -- Only the manager who made the save can undo it. Locking its audit rows
  -- makes a second Undo of the same save wait, then see the result of the first.
  PERFORM 1 FROM rotation_audit
   WHERE batch_id = p_batch_id AND actor_id = (SELECT auth.uid())
   ORDER BY id FOR UPDATE;

  -- v_batch_seq is the save's last write, so anything higher came after it
  SELECT max(seq),
         COALESCE(array_agg(rotation_id) FILTER (WHERE action = 'INSERT'), '{}'),
         COALESCE(array_agg(rotation_id) FILTER (WHERE action = 'DELETE'), '{}')
    INTO v_batch_seq, v_created_ids, v_deleted_ids
    FROM rotation_audit
   WHERE batch_id = p_batch_id AND actor_id = (SELECT auth.uid());

  IF v_batch_seq IS NULL THEN
    RAISE EXCEPTION 'This save can''t be undone: it wasn''t found' USING ERRCODE = 'RT409';
  END IF;

  -- P-02: the caller must still actively manage everyone in the save
  FOR v_user_id IN
    SELECT DISTINCT user_id FROM rotation_audit
     WHERE batch_id = p_batch_id AND actor_id = (SELECT auth.uid())
  LOOP
    IF NOT is_manager_of_user(v_user_id) THEN
      RAISE EXCEPTION 'Not authorized: you don''t manage everyone involved';
    END IF;
  END LOOP;

  -- Lock the rows to remove, so they can't change after these checks
  PERFORM 1 FROM rotations WHERE id = ANY(v_created_ids) ORDER BY id FOR UPDATE;

  -- Each created row must still be there, and creating it must be its only
  -- audit entry. Locking, unlocking or editing it would have added another.
  IF (SELECT count(*) FROM rotations WHERE id = ANY(v_created_ids)) <> cardinality(v_created_ids)
     OR EXISTS (
       SELECT 1 FROM rotation_audit
        WHERE rotation_id = ANY(v_created_ids) AND batch_id IS DISTINCT FROM p_batch_id
     )
  THEN
    RAISE EXCEPTION 'This save can''t be undone: a rotation it added has changed since'
      USING ERRCODE = 'RT409';
  END IF;

  -- Each deleted row must still be gone, with nothing recorded since
  IF EXISTS (SELECT 1 FROM rotations WHERE id = ANY(v_deleted_ids))
     OR EXISTS (
       SELECT 1 FROM rotation_audit
        WHERE rotation_id = ANY(v_deleted_ids) AND seq > v_batch_seq
     )
  THEN
    RAISE EXCEPTION 'This save can''t be undone: a rotation it removed has been restored or changed since'
      USING ERRCODE = 'RT409';
  END IF;

  DELETE FROM rotations WHERE id = ANY(v_created_ids);

  -- v_order is 0 for the oldest rows. Rows created together share a number.
  FOR v_before, v_order IN
    SELECT before_data,
           dense_rank() OVER (ORDER BY (before_data->>'created_at')::timestamptz) - 1
      FROM rotation_audit
     WHERE batch_id = p_batch_id AND actor_id = (SELECT auth.uid()) AND action = 'DELETE'
     ORDER BY rotation_id
  LOOP
    v_old := jsonb_populate_record(NULL::rotations, v_before);

    -- Only a row that has changed since the save can block the restore, even if
    -- it overlapped before that change. If unchanged rows could block it too, a
    -- row that already overlapped something could never be restored.
    IF EXISTS (
      SELECT 1 FROM rotations r
       WHERE r.user_id = v_old.user_id
         AND r.locked = true
         AND NOT (r.end_date < v_old.start_date OR r.start_date > v_old.end_date)
         AND EXISTS (SELECT 1 FROM rotation_audit a
                      WHERE a.rotation_id = r.id AND a.seq > v_batch_seq)
    ) THEN
      RAISE EXCEPTION 'This save can''t be undone: a locked rotation on those days has changed since'
        USING ERRCODE = 'RT409';
    END IF;

    IF v_old.rotation_type = 'onboard' THEN
      v_rotation_pair_id := managed_rotation_pair(v_old.user_id);

      IF v_rotation_pair_id IS NOT NULL AND EXISTS (
        SELECT 1
          FROM managed_onboard_rotations(v_rotation_pair_id, v_old.start_date, v_old.end_date) o
         WHERE o.rotation_id <> ALL(v_deleted_ids) -- rows this Undo has just put back
           AND EXISTS (SELECT 1 FROM rotation_audit a
                        WHERE a.rotation_id = o.rotation_id AND a.seq > v_batch_seq)
      ) THEN
        RAISE EXCEPTION 'This save can''t be undone: the partner''s onboard days have changed since'
          USING ERRCODE = 'RT409';
      END IF;
    END IF;

    -- Crew devices skip rows not updated since their own copy, and rows created
    -- before they last cleared their schedule. Set both so they show this row.
    -- The apps also use created_at to find the oldest label on a day and rows
    -- created together, so keep the order and groups of the restored rows. They
    -- still count as newer than every row this Undo didn't restore.
    v_old.created_at := now() + v_order * interval '1 millisecond';
    v_old.updated_at := now();
    INSERT INTO rotations SELECT v_old.*;
  END LOOP;
END;
$$;
