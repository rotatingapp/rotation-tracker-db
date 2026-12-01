-- 021: atomic rotation saves, and an Undo that can only reverse its own save
--
-- The bulk RPC only returned a count, so the management app compared the
-- member's rotation ids before and after saving to work out which were new.
-- If the first read failed, every existing rotation looked new. Undo, or the
-- /year rollback, could then delete a member's whole schedule, even locked rows.
--
-- Now the database records what each save did:
--   manager_apply_rotation_batch — applies a save's creates and deletes, for
--     one or more members, in one transaction. Its audit rows share a batch id.
--   manager_undo_rotation_batch  — takes only that id. It reverses the save
--     from the audit log, or refuses and changes nothing.
--
-- Undo never uses row contents or rotation ids from the caller. Deleted rows
-- come back from rotation_audit.before_data, keeping their ids and details.
-- Only their times change. updated_at becomes the time of the Undo, and so does
-- created_at, plus a few milliseconds to keep rows restored together in order.
-- Acknowledgements can't be restored because managers must never be able to
-- write them (see 020), so the member has to acknowledge the row again.
--
-- The older manager RPCs are unchanged, so apply this BEFORE deploying the app
-- that uses it.
--
-- SQLSTATE RT409 means the schedule has changed, so nothing was saved or undone.

-- Run this file as one transaction. Every rotation save writes to rotation_audit, so a long
-- wait for its lock would block saves in both apps. If it times out or deadlocks, nothing has
-- changed: check that, then run it again.
SET LOCAL lock_timeout = '800ms';

-- ── 1. Batch id and write order on the audit log ────────────────────────────
-- batch_id is NULL for every write that isn't part of a batch, including all
-- existing rows, so none of those can be undone this way.
--
-- seq records the order of writes. created_at can't: it's when the transaction
-- began, so a transaction that started first can still write last. Writes to
-- one rotation wait for each other, so their seq order is always right.
-- Existing rows get lower numbers than any new row. Adding seq rewrites the
-- table, which briefly blocks rotation saves.

ALTER TABLE public.rotation_audit ADD COLUMN batch_id UUID;
ALTER TABLE public.rotation_audit ADD COLUMN seq BIGINT GENERATED ALWAYS AS IDENTITY;

CREATE INDEX idx_rotation_audit_batch ON public.rotation_audit(batch_id)
  WHERE batch_id IS NOT NULL;
CREATE INDEX idx_rotation_audit_rotation ON public.rotation_audit(rotation_id, seq);

-- Same as 010, plus batch_id. Only manager_apply_rotation_batch sets the
-- setting, for its own writes. API callers can't set it themselves.
-- CREATE OR REPLACE keeps the grants from 014, where no API role may run this.
CREATE OR REPLACE FUNCTION public.audit_rotation_write()
RETURNS TRIGGER
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public
AS $$
DECLARE
  v_actor_role TEXT;
  v_user_id    UUID;
  v_rotation_id UUID;
BEGIN
  IF TG_OP = 'DELETE' THEN
    v_user_id     := OLD.user_id;
    v_rotation_id := OLD.id;
  ELSE
    v_user_id     := NEW.user_id;
    v_rotation_id := NEW.id;
  END IF;

  IF (SELECT auth.uid()) = v_user_id THEN
    v_actor_role := 'crew';
  ELSE
    v_actor_role := 'manager';
  END IF;

  INSERT INTO rotation_audit (
    rotation_id, user_id, actor_id, actor_role, action, before_data, after_data, batch_id
  )
  VALUES (
    v_rotation_id,
    v_user_id,
    (SELECT auth.uid()),
    v_actor_role,
    TG_OP,
    CASE WHEN TG_OP = 'INSERT' THEN NULL ELSE to_jsonb(OLD) END,
    CASE WHEN TG_OP = 'DELETE' THEN NULL ELSE to_jsonb(NEW) END,
    NULLIF(current_setting('app.rotation_batch_id', true), '')::uuid
  );

  IF TG_OP = 'DELETE' THEN RETURN OLD; ELSE RETURN NEW; END IF;
END;
$$;

-- ── 2. Save ─────────────────────────────────────────────────────────────────
-- p_creates: [{"user_id","start_date","end_date","rotation_type","crew_member",
--              "notes"?, "location"?}]. Members may be mixed.
-- Returns {"batch_id", "created", "deleted"}.
--
-- The rules for new rows match manager_bulk_create_rotations (020): P-01
-- locked overlap, P-02 active manager and P-05 partner overlap. Each row is
-- checked and inserted in turn, so clashes between two partners in the same
-- plan are caught. Any error undoes the whole save (P-03).

CREATE FUNCTION public.manager_apply_rotation_batch(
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
      RAISE EXCEPTION 'Not authorized: caller is not an active manager of user %', v_user_id;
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
      v_rotation_pair_id := NULL;
      SELECT cp.rotation_pair_id
        INTO v_rotation_pair_id
        FROM crew_assignments ca
        JOIN crew_positions cp ON cp.id = ca.position_id
       WHERE ca.user_id = v_user_id
         AND (ca.end_date IS NULL OR ca.end_date >= CURRENT_DATE)
       LIMIT 1;

      IF v_rotation_pair_id IS NOT NULL THEN
        SELECT r.id INTO v_conflict
          FROM crew_assignments partner_ca
          JOIN rotations r ON r.user_id = partner_ca.user_id
         WHERE partner_ca.position_id = v_rotation_pair_id
           AND (partner_ca.end_date IS NULL OR partner_ca.end_date >= CURRENT_DATE)
           AND r.rotation_type = 'onboard'
           AND NOT (r.end_date < v_start_date OR r.start_date > v_end_date)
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
      v_row->>'notes', v_row->>'location', 'manager', false, COALESCE(p_requires_ack, false)
    );
    v_created := v_created + 1;
  END LOOP;

  PERFORM set_config('app.rotation_batch_id', '', true);

  RETURN jsonb_build_object('batch_id', v_batch_id, 'created', v_created, 'deleted', v_deleted);
END;
$$;

REVOKE ALL ON FUNCTION public.manager_apply_rotation_batch(JSONB, UUID[], BOOLEAN) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.manager_apply_rotation_batch(JSONB, UUID[], BOOLEAN) TO authenticated, service_role;

-- ── 3. Undo ─────────────────────────────────────────────────────────────────
-- Reverses one whole save, or raises an error and changes nothing. Its own
-- writes have no batch id, so an Undo can't itself be undone.

CREATE FUNCTION public.manager_undo_rotation_batch(p_batch_id UUID)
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
      RAISE EXCEPTION 'Not authorized: caller is not an active manager of user %', v_user_id;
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
      v_rotation_pair_id := NULL;
      SELECT cp.rotation_pair_id
        INTO v_rotation_pair_id
        FROM crew_assignments ca
        JOIN crew_positions cp ON cp.id = ca.position_id
       WHERE ca.user_id = v_old.user_id
         AND (ca.end_date IS NULL OR ca.end_date >= CURRENT_DATE)
       LIMIT 1;

      IF v_rotation_pair_id IS NOT NULL AND EXISTS (
        SELECT 1
          FROM crew_assignments partner_ca
          JOIN rotations r ON r.user_id = partner_ca.user_id
         WHERE partner_ca.position_id = v_rotation_pair_id
           AND (partner_ca.end_date IS NULL OR partner_ca.end_date >= CURRENT_DATE)
           AND r.rotation_type = 'onboard'
           AND NOT (r.end_date < v_old.start_date OR r.start_date > v_old.end_date)
           AND r.id <> ALL(v_deleted_ids) -- rows this Undo has just put back
           AND EXISTS (SELECT 1 FROM rotation_audit a
                        WHERE a.rotation_id = r.id AND a.seq > v_batch_seq)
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

REVOKE ALL ON FUNCTION public.manager_undo_rotation_batch(UUID) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.manager_undo_rotation_batch(UUID) TO authenticated, service_role;
