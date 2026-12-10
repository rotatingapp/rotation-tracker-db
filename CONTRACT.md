# rotation-tracker-db Cross-App Contract

**Single source of truth for cross-app column dependencies.**

Updated when schema changes. Never remove a column listed here without coordinating both app repos. Both the management app (`manage.rotationtracker.app`) and the crew app (`rotationtracker.app`) share the `rotation-tracker-db` schema via git submodule. This document records every column each app reads from tables it does not own, and which columns are safe to add or change without coordination.

---

## Management app reads from crew-owned tables

The management app (`manage.rotationtracker.app`) reads from these crew-app-owned tables. Direct `SELECT` on these tables is **not allowed** from the management app — access is only via SECURITY DEFINER RPCs that enforce RLS at the function boundary. **Exception:** `important_dates` grants managers a direct-SELECT RLS policy (migration 012) because rows are per-member, not per-vessel — see its rows below.

| Table | Columns Read | Access Method | Consumer Purpose |
|-------|-------------|---------------|-----------------|
| `rotations` | `id, user_id, start_date, end_date, rotation_type, crew_member, is_projected` | `get_vessel_rotations` SECURITY DEFINER RPC | Gantt display — reads vessel crew rotations for schedule rendering |
| `rotations` | `id, user_id, start_date, end_date, rotation_type, crew_member, is_projected, locked, created_via, updated_at` | `manager_upsert_rotation`, `manager_delete_rotation` SECURITY DEFINER RPCs | Manager writes — read-before-write for overlap detection and lock checks. From 031 they refuse a locked row with `RT423` (see "Locked and manager-scheduled rotations") |
| `profiles` | `id, display_name, avatar_url` | `get_vessel_rotations`, `lookup_user_by_id`, `lookup_users_by_ids` SECURITY DEFINER RPCs | Crew member display names and avatars in Gantt and invite flows |
| `auth.users` | `id, email` | `lookup_user_by_email`, `lookup_users_by_ids` via `JOIN auth.users u ON u.id = p.id` — SECURITY DEFINER RPCs | Email-based crew invite lookup; `u.email::text` cast required (B-08: `auth.users.email` is `varchar(255)`) |
| `important_dates` | `id, user_id, date, label, priority, recur_yearly, created_by` | Direct SELECT — "Managers read important dates for assigned crew" RLS policy (migration 012, uses `is_manager_of_user`) | Smart projector inputs (`/year` workspace + `crew/[memberId]` loader, flag-gated) |
| `important_dates` | writes: `user_id, date, label, priority, recur_yearly, created_by` | `manager_add_important_date`, `manager_delete_important_date` SECURITY DEFINER RPCs (migration 018) | Manager-entered dates, **max 3 per crew member** (cap enforced in the add RPC). `created_by <> user_id` marks manager authorship; the delete RPC refuses crew-entered rows. Crew own-CRUD RLS is untouched — members see/edit/delete every row on their own calendar, and the crew app syncs manager rows with no code change (`select('*')`). |

**Note on email access:** `profiles` does NOT have an `email` column. Email must be read from `auth.users` via a `JOIN` inside a SECURITY DEFINER RPC. The cast `u.email::text` is mandatory (B-08). Never query `profiles.email` (B-09).

---

## Crew app reads from management-owned tables

The crew app (`rotationtracker.app`) reads from these management-app-owned tables. The crew app uses direct `SELECT` on these tables via RLS-scoped queries (the crew user must be a member of the org).

| Table | Columns Read | Access Method | Consumer Purpose |
|-------|-------------|---------------|-----------------|
| `org_events` | `id, vessel_id, event_type, title, start_date, end_date, description, color, updated_at` | Direct SELECT (RLS: current role in an accepted organisation, 026) | Calendar overlay, events list display, and TOAST-02 change detection (`updated_at` stamp comparison across syncs) |
| `org_memberships` | `id, org_id, user_id, role, accepted_at, manager_access_paused_at` | Direct SELECT (RLS: own membership) | Org context hydration — determines which org/vessel the crew member belongs to. From 034, `manager_access_paused_at` is the Manager access switch (see "Manager access switch and leaving") |
| `crew_assignments` | `id, position_id, user_id, start_date, end_date` | Direct SELECT (RLS: own role in an accepted organisation, 026) | Active assignment detection — determines which position the crew member is in |
| `crew_positions` | `id, vessel_id, title, is_rotating, rotation_pair_id, sort_order` | Via `crew_assignments` JOIN | Position title display; `is_rotating` and `rotation_pair_id` determine partner pairing |
| `vessels` | `id, org_id, name, vessel_type` | Via `org_memberships` JOIN | Vessel name display in crew UI |
| `organizations` | `id, name` | Via `org_memberships` JOIN | Org name display; determines the crew member's organizational context |

---

## Acknowledgement loop: `rotation_acks` (migration 020) — crew-written, manager-read

A third ownership quadrant. The crew app INSERTs/UPDATEs rows for the member's **own**
rotations only (`delivered_at` on arrival, `acknowledged_at` on explicit tap); the
management app has read-only access via `is_manager_of_user`. **Managers have no write
path — acks cannot be faked** (X-03 replay fixture guards this). The manager RPCs
(SECURITY DEFINER) delete a rotation's ack row when its content changes, since the
member acknowledged the old content.

| Column | Written by | Read by | Purpose |
|--------|-----------|---------|---------|
| `rotation_id` (PK, FK→rotations CASCADE) | crew | both | one ack state per rotation |
| `user_id` | crew (must = auth.uid()) | both | the member; manager-read scope key |
| `delivered_at` | crew (on sync/realtime arrival) | management | "their device has it" |
| `acknowledged_at` | crew (explicit tap) | management | "the human confirmed it" |

Related: `rotations.requires_ack BOOLEAN` (migration 020) — set only through
`manager_upsert_rotation` / `manager_bulk_create_rotations` (both gained
`p_requires_ack BOOLEAN DEFAULT false`; old signatures were DROPPED, not overloaded).

---

## Batch saves and Undo (migration 021) — management only

Paint, Auto-fill and `/year` save through `manager_apply_rotation_batch`. It applies a
save's creates and deletes, for one or more members, in one transaction. Their
`rotation_audit` rows share a `batch_id`. `manager_undo_rotation_batch` takes only that
ID and reverses the whole save, or refuses and changes nothing (X-04 replay fixture).

- **Never work out what a save created by comparing reads.** That once let Undo delete
  existing schedules.
- **Undo depends on `rotation_audit`.** It restores rows from `before_data` and uses `seq`
  for the order of writes. Don't edit or trim the log, or turn off `trg_rotation_audit`,
  without changing Undo.
- **Changing `rotations` columns:** Undo restores every column from the saved copy of the
  row. A column added since then comes back as `NULL`, even if it has a default. If it's
  `NOT NULL`, Undo fails without changing anything. If a column has been renamed or removed,
  its saved value is lost. Update Undo in the same migration.
- **Crew app:** a restored rotation keeps its original `id`, but `updated_at` becomes the
  time of the Undo. So does `created_at`, plus a few milliseconds where needed to keep rows
  restored together in order. Crew devices skip rows created before they last cleared their
  schedule, so an old `created_at` could leave a row hidden.
- **Restored rows count as newer than rows Undo didn't restore.** Both apps remove the
  oldest label when a third is painted on a day, so after an Undo they may remove a
  different one. If a restored row is a projection, crew's Clear Last treats it as one of
  the latest.
- **Acknowledgements** aren't restored because managers can't write them. A crew dashboard
  that's already open may not ask for one again until it's reopened.
- **Later changes:** any later write to one of the save's rotations blocks Undo, even if
  that write has been undone. From 031, a write that only moved `updated_at` isn't recorded,
  so it doesn't block Undo. Undoing a newer save of the same rotation doesn't make the
  older save undoable. A locked or partner onboard row that overlaps a restored one also
  blocks Undo if it changed after the save, even if it already overlapped.
- **SQLSTATE `RT409`:** the schedule has changed, so nothing was saved or undone.

---

## Partner links and shared calendars (migrations 022–024)

| What | How to use it |
|------|---------------|
| `partnerships` writes | Use `create_link_code`, `accept_link_code` and `dissolve_partnership`. Apps can't insert or update rows directly. Inviters can still delete their own rows, which ends the link for both people. Each person can have one partner. |
| Shared calendar | Only through `get_shared_calendar(p_token text)`. It returns `share_label`, the settings the page uses (`seafarerName` only if there's no label), and each rotation's `start_date, end_date, crew_member, rotation_type`, or `NULL` if the token doesn't match. Don't add IDs, notes, locations or other settings. |
| `share_links` reads | By the owner, or a manager of that person ("View as crew"). Never anonymously. |
| `rotations` and `profiles` | Can't be read anonymously. A request without a login must get an error, not an empty list, because crew sync treats an empty list as "nothing on the server". |

`get_shared_calendar` reads `profiles.settings`. If you rename that column or any setting the function lists, update the function and the crew share page together.

---

## Organisation invites (migrations 025 and 026)

| What | How to use it |
|------|---------------|
| Pending invites | `list_my_org_invites()` returns the caller's own: `membership_id, invite_version, org_name, vessel_name, role, inviter_name, inviter_email, invited_at`. The inviter is `NULL` unless the database recorded who sent it. The organisation and vessel names are whatever the manager typed. Names are cut to 100 characters. Each recorded inviter gets one place, and their next invite appears after the first is answered. |
| Answering one | `respond_to_org_invite(p_membership_id, p_invite_version, p_accept)` returns `accepted`, `declined` or `unavailable`. Pass the exact version the person saw: it fixes the organisation, role and sender, but not names. If they've already accepted that version, either answer returns `accepted` and changes nothing. Opening an invite link must never accept it. |
| New memberships | The database sets `id`, `created_at`, `invited_by`, `invite_version` and `inviter_verified`. Managers can only invite people as `crew`. From 026, every invite is pending until that person accepts. The only exception is a creator joining their own organisation while it has no members, which is also the only time people can add themselves. Apps can't change who created an organisation. |
| Changing rows | Apps can't update `org_memberships`, and can only update `end_date` on `crew_assignments`. Deleting a membership also ends that person's assignments in that organisation. From 033, an ended role's end date can only stay or move earlier, kept roles and their positions can't be changed or deleted, and a vessel's organisation and a position's vessel can't change (see "Roles, kept history and one vessel"). |
| What crew can see | From 026, crew only see their own assignments and vessel events in organisations they've accepted. |

The membership trigger and `list_my_org_invites` use `org_memberships.invited_by` and `created_at`. `can_bootstrap_org` and `keep_org_creator` use `organizations.created_by`. Don't rename or remove these columns without updating those functions and triggers.

---

## Accepted access (migration 027)

| What | How to use it |
|------|---------------|
| Who a manager can access | `is_manager_of_user` needs the person to have a current role and an accepted membership in that role's organisation. Removing them ends access straight away. Anyone who hasn't accepted or isn't a member has no schedule to show, apart from a removed member's kept past (030). **Don't treat that as an empty schedule.** |
| Giving someone a role | They need a membership in the position's organisation, which can be pending, so add it first. The `INSERT` policy uses `can_assign(position, user)`, which only tells that organisation's managers and vessel admins who's a member. |
| `get_vessel_rotations` | For the vessel's managers and vessel admins only. It only returns people who have accepted. Once a role has ended, it only returns rotations that overlap it and weren't written after its last day (UTC). `rotation_audit` decides that, because devices choose a rotation's `created_at`. From 030 it also returns the past rotations of people who had accepted and were then removed: only what was written by the day before removal, with `end_date` cut at that day. Saves, Undo and delete refuse them. From 033, an ended role only counts if it ran on or after the day (UTC) the person accepted, both here and in what's kept when they're removed. |
| Partner checks | Saves and Undo only use positions in organisations the caller manages, and only include people who have accepted there. If someone has several roles, the earliest one sets their partner position. |
| Editing a rotation | `manager_upsert_rotation` raises `RT409` and changes nothing, its acknowledgement included, if the rotation is gone or belongs to someone else. A successful edit still clears its acknowledgement. |
| Acknowledgements | In `manager_apply_rotation_batch`, a rotation's own `requires_ack` is used instead of `p_requires_ack`. Send it for days that haven't changed. |
| Errors | Save, Undo and delete errors never include a user ID. |
| Kept history and 031 | The kept history ignores the audit rows of 031's one-off clean-up (actor `00000000-0000-0000-0000-000000000031`), so rows it unlocked still show. |

---

## Locked and manager-scheduled rotations (migration 031)

Only managers lock and unlock. While someone has a manager, locked days and days a manager
scheduled are the manager's to change.

| What | How it works |
|------|--------------|
| Locking | Only `manager_set_rotation_lock(p_rotation_id, p_locked)`. Managers can lock their own rows too. Nobody can lock or unlock with a direct write. |
| `is_managed_crew(p_user_id uuid) → boolean` | True when that person has a current role (`crew_assignments.end_date` NULL or today or later) on a vessel of an organisation where their membership is accepted and an accepted manager or vessel admin exists (which can be the person themselves). It only answers for the caller and the caller's partner (`get_partner_id()`), and is `false` for anyone else or with no sign-in. Signed-in users can call it; the crew app uses it. |
| Read-only for crew and partners | A row is the manager's while `is_managed_crew(owner)` is true and the row is `locked` or `created_via = 'manager'`. That includes a manager's or purser's own days scheduled in management. Once nobody manages the owner, those rows are theirs to edit and delete, but they keep `locked` and `created_via` as they are. |
| Direct writes never raise because of these rules | A direct `INSERT` never creates a locked row, a manager-marked row or one waiting for an acknowledgement: a new row marked `created_via = 'manager'` is skipped while the owner is managed, and any other new row is saved with `created_via = 'crew'`, `locked = false`, `requires_ack = false`. An `UPDATE` (or upsert) of a row the manager holds keeps the server's copy: if it differed, `updated_at` moves so the device downloads that copy again; if not, nothing is written. On any other row, `id`, `user_id`, `created_via`, `locked` and `requires_ack` keep their values and everything else can change. `DELETE` of a row the manager holds affects 0 rows. Apps must re-read the server's copy rather than trust what they sent. |
| Who can write directly | The owner and their partner can insert and update; only the owner can delete. Managers can't write rotations directly at all: management uses the manager functions only. |
| `RT423` | `manager_delete_rotation`, and `manager_upsert_rotation` when editing an existing row, raise `'Rotation is locked: unlock it first'` with SQLSTATE `RT423` for a locked row. It comes after the access check, so only that person's managers see it. Unlock with `manager_set_rotation_lock`, then edit or delete. The batch save still refuses locked rows with its own `P0001` error. |
| Reset All | Deleting by `user_id` and `is_projected` leaves the rows the manager holds on the server (while the person is managed). The crew app should keep them on the device too. From the crew release after 032, Reset All uses `clear_my_rotations`, which deletes the same rows (see "Reset All and clear times"). |
| Audit log | An update that only moved `updated_at` isn't recorded (it doesn't block Undo or hide kept history). |
| One-off clean-up | 031 unlocked every locked row that no manager had locked, and set `created_via = 'crew'` (with `requires_ack = false`) on rows the person added themselves that were marked as the manager's, when that person has never managed. Its audit rows have actor and batch `00000000-0000-0000-0000-000000000031`, a made-up user nobody can sign in as. Management may want to label it rather than show the ID. |

---

## Reset All and clear times (migration 032): crew app only

Reset All is timed by the server's clock, so rows it removed stay removed whichever device
still has a copy.

| What | How it works |
|------|--------------|
| `clear_my_rotations(p_projected boolean) → timestamptz` | Deletes the caller's rows of one type, the same rows 031's delete policy lets them delete (so rows the manager holds stay while they're managed). A row with no `is_projected` value counts as confirmed. Saves the server's time, to the millisecond, in the profile column for that type and returns it. The time never moves back: a later clear keeps the later time. Raises `42501` when nobody is signed in or `p_projected` is NULL. Signed-in users can call it. |
| `profiles.rotations_cleared_at`, `profiles.projections_cleared_at` | NULL until the person first clears that type with the function. Only `clear_my_rotations` writes them: a direct insert, update or upsert of a profile keeps them as they are, and the settings upload still saves its settings. The person and their partner can read them through the profiles select policy. Managers don't see them: the lookup functions return fixed columns. |
| Direct writes after a clear | A direct `INSERT` (or upsert) of a row that isn't on the server is skipped without an error when both its `created_at` and `updated_at` are before its owner's clear time for its type (strictly earlier). This applies to the owner's and their partner's direct writes. Rows already on the server are updated as before, whatever their times. The manager functions, Undo and the service role aren't affected. Apps must re-read the server's copy rather than trust what they sent. |
| `rotation_clear_time(p_user_id uuid, p_projected boolean) → timestamptz` | The owner's clear time for one type, for the caller or their partner, and NULL for anyone else. The direct-write rule above uses it. It holds the owner's profile until the write ends, so a clear and an upload of the same person's rows wait for each other. A profile upsert that sets `id` waits for that hold too, briefly. |
| Other deletes | Clear Future, Clear Last and single deletes keep using direct deletes and set no clear time. |
| Crew devices | A device should treat a row as cleared when both its times are before the server's clear time for its type, and re-date rows it made while the clear was running so they aren't treated as cleared. Rows the manager holds that are older than a clear are ones the clear kept, so devices should keep showing them. |
| Older crew versions | They delete directly and keep their clear time in the settings JSON only. 032 doesn't change that: those clears set no server time. Their uploads follow the direct-write rule once the person has cleared with the function. |
| Management | Nothing to change. Its writes go through the manager functions. A manager write that overlaps a crew clear by under a second can restore a row the crew app then hides; this is accepted. |

---

## Roles, kept history and one vessel (migration 033)

| What | How it works |
|------|--------------|
| One vessel per organisation | The unique index `vessels_one_per_org` allows one vessel per organisation: a second `INSERT` raises `23505`. Apps can't delete a vessel (a `DELETE` affects 0 rows). Deleting the organisation still deletes it. |
| Owners don't change | Apps can't change `vessels.org_id` or `crew_positions.vessel_id` (`42501`). Their other columns can be updated as before. |
| Only roles held while accepted | An ended role only counts for managers if it ran on or after the day (UTC) the person accepted their current membership, in `get_vessel_rotations` and in what's kept when they're removed. A role still running that day counts in full. Someone who accepts and is removed on the same day keeps nothing. |
| `RT410`: an ended role | Once a role's `end_date` is before today, apps can only keep it or move it earlier. Clearing it or moving it later raises `'This role has ended: add a new role instead'` with SQLSTATE `RT410`. A current role (no end date, or today or later) can still be ended, moved or cleared. An ended role that isn't kept can still be deleted. To bring someone back, add a new role. |
| `RT412`: a kept role | A role kept for someone who was removed (025, 030) can't be deleted or have its `end_date` changed by apps (`RT412`), and neither can a position with a kept role be deleted. Deleting the organisation, or the person's account, still removes everything. |
| `has_kept_history(p_assignment_id uuid, p_position_id uuid) → boolean` | True if that role, or a role in that position, is kept. Only the organisation's managers and vessel admins can get true. Signed-in users can call it. |
| `manager_reassign_role(p_assignment_id uuid, p_position_id uuid, p_start_date date) → uuid` | Moves someone's open role to another position in the same organisation from `p_start_date`, in one step, and returns the new role's id. Every open role they have in that organisation ends the day before `p_start_date`; one that wouldn't have started by then is removed instead. Rotations, acknowledgements, locks and Undo are unchanged. It allows the same people as `can_assign`, so pending members and the manager themselves can be reassigned. Signed-in users can call it. |
| Reassign errors | `RT409`: the role is gone, has ended or isn't the caller's to change, or they already hold that position (so a repeated Reassign raises `RT409`). `42501`: the position isn't in the role's organisation, or they can't be given it. `22004`: an argument is missing. Nothing is saved after an error. |
| Management | Reassign should call `manager_reassign_role` rather than add a role. Show `RT410` and `RT412` as refusals, not as missing access. A future-dated Reassign leaves the old role current until the day before. |
| Crew app | Nothing to change. Reassign leaves one current role. |

---

## Manager access switch and leaving (migration 034)

Each accepted crew membership has a Manager access switch. Only the crew member changes it.

| What | How it works |
|------|--------------|
| `org_memberships.manager_access_paused_at` | NULL means on: the organisation's managers have 027's access. A time means off since then. Only an accepted membership that isn't a manager or vessel admin can be off (constraint `manager_access_only_for_accepted_crew`), so a pending invite is always on and accepting starts on. Apps can't write it directly: use `set_manager_access`. The person and the organisation's managers can read it. |
| `set_manager_access(p_org_id uuid, p_on boolean) → timestamptz` | Turns the caller's own switch in that organisation on (returns NULL) or off (returns the time it went off). Off when it's already off keeps the first time. `RT409` if the caller has no accepted crew membership there, including a manager's own membership; `42501` with no sign-in or a NULL argument. Signed-in users only. |
| The cut-off | The last day managers see is the day before the pause, as a UTC date: `(manager_access_paused_at AT TIME ZONE 'UTC')::date - 1`. Both apps should show that date, not one worked out from the phone's time zone. |
| While it's off: direct reads | `is_manager_of_user` is false for the person, so managers read none of their `rotations`, `rotation_audit`, `rotation_acks`, `important_dates` or `share_links`, and realtime sends them nothing. The person and their partner read everything as before. |
| While it's off: manager writes | Every manager function refuses the person (`Not authorized`), all-or-nothing: save, bulk, batch, Undo, delete, lock, unlock and important dates. Reassign, End role and removal still work. |
| While it's off: `get_vessel_rotations` | Returns the person's confirmed rows that start by the cut-off, cut to end there, plus rows a manager scheduled or locked (`created_via = 'manager'` or `locked`) at full length. Either kind is left out if anyone wrote to it on or after the pause day (UTC), going by `rotation_audit`. Never projections. Management should show the person's row as read-only. |
| While it's off: partner checks | Only the person's onboard days that a manager scheduled or locked count in the partner-pair check, and only those can appear in its error. |
| While it's off: crew side | Nothing changes for the crew member: `is_managed_crew` is unchanged, so days a manager scheduled or locked stay the manager's (031). |
| Share links | Separate from the switch: a share link keeps working while it's off. To stop an existing link, the person makes a new one. |
| `leave_organisation(p_org_id uuid) → boolean` | Deletes the caller's own accepted crew membership, like a manager removing them: roles end yesterday, future roles are deleted and the past is kept (025, 030, 033). Returns false for a manager's membership, a pending invite or no membership; `42501` with no sign-in or a NULL argument. Signed-in users only. Afterwards the days a manager scheduled or locked are the person's to change, unless they still have a current role in another organisation with a manager: `is_managed_crew` (031) looks at every organisation, so those days stay held until then. |
| Removed or left while off | What's kept stops at the cut-off, if that's earlier than the day before removal. |
| Other organisations | The switch is per organisation. Accepting another organisation's invite gives that organisation's managers the usual access, whatever the switch says elsewhere. |
| Management | Select the new column to show "Access paused since {date}". Treat a paused person as read-only, not as gone. |

---

## Agreed locks (migration 035): crew app only

A person, or both people in a partner link, can lock a date range of their confirmed days.
It's separate from the manager's `rotations.locked`. Managers can't read it and aren't
stopped by it, so management has nothing to change.

| What | How it works |
|------|--------------|
| `agreed_locks` | One row per person per lock: `id, group_id, user_id, start_date, end_date, locked_by, locked_at, unlocked_by, unlocked_at, updated_at`. Both rows of a pair lock share `group_id`. An active lock has `unlocked_at` NULL. Unlocked rows stay, so the other person's app can show who unlocked it. The person and their current partner can read it; nobody can write it directly; anon gets `42501`, not an empty list. |
| `lock_agreed_range(p_start_date date, p_end_date date) → setof agreed_locks` | Locks the range for the caller and their partner, if they have one, and returns the new rows. At most 366 days, and past dates are allowed. `RT409` if it overlaps an active lock of either person (`'Already locked: X to Y'`) or the partner link changed while it ran; `22023` for a missing or bad range; `42501` with no sign-in. Signed-in users only. |
| `unlock_agreed_range(p_group_id uuid) → setof agreed_locks` | Unlocks the group's active rows of the caller and their current partner, setting `unlocked_by` to the caller, and returns them. Returns no rows, without an error, if there was nothing to unlock. Signed-in users only. |
| `agreed_lock_ranges(p_user_id uuid) → table(start_date, end_date)` | A person's active ranges, for the caller or their partner, and nothing for anyone else. The rules below use it. |
| Direct writes on locked days | For a person with an active lock, direct writes (the owner's and their partner's) never raise because of it. A new confirmed row that overlaps the range is skipped. A change keeps the server's copy, with a new `updated_at`, if it would change which of the row's days are in the range, or any other field of a row with days in it; days outside the range can change. A delete of a confirmed row that overlaps the range affects 0 rows. Projections are never locked. Apps must re-read the server's copy rather than trust what they sent. |
| Waiting | A new row or an upload of an existing one holds the owner's profile (see `rotation_clear_time`), so it and a lock or Reset All of the same person wait for each other. A direct delete or update doesn't hold the profile, so it never waits on a lock or Reset All that way; one that races a new lock counts as made just before it. |
| Splitting rows | Keep the original `id` on the piece that holds the locked days. A row can't be split into two pieces that both hold locked days: the second piece is a new row on locked days, so it's skipped. |
| Reset All | `clear_my_rotations(false)` keeps confirmed rows that overlap an active lock, and moves `updated_at` to now on any it kept that were last changed before the time it returns, so devices don't treat them as cleared. It never moves a row's `updated_at` back. The audit log skips that change. Known limit: an upload from another device that waited for the Reset All dates the row it changes (or keeps) with its own start time, which can be a little before the saved clear time. So apps must not drop a confirmed row as cleared while it overlaps an active lock of its owner. |
| Not a manager lock | It never sets `locked` or `created_via`, and `is_managed_crew`, the manager functions, Undo and `get_vessel_rotations` ignore it. |
| Partner links | When a link ends, each person keeps their own row and can still unlock it. A later partner can read and unlock it too, and sees the earlier partner only as an id in `locked_by` or `unlocked_by`. |
| Accounts | Deleting an account deletes its lock rows and clears its id from other rows' `locked_by` and `unlocked_by`. |
| Older crew versions | They don't know about locks, so their writes on locked days snap back at the next download as above. A split they make of a row that runs into the range can leave an extra row on the day they painted. |

---

## Schengen settings (migration 028): crew app only

`schengen_settings` has one row per user with their nationality, permit, visa and trips. **Only the owner can use it.** Never let managers, partners or share links read it, use it in a function that bypasses row security, or add it to the realtime publication. The service role has no access either.

- Don't put any of this in `profiles.settings`, because partners can read that.
- To save, update the row whose `version` matches the one the app read, and add 1 to it. If nothing changes, another device saved first, so read and merge again.
- The app can't delete rows. Reset All saves the default settings.
- Deleting an account deletes its row, but existing rules can stop an account being deleted. `rotation_audit` needs to know who made each change, so admins can't delete an account that has rotations. `invited_by` can stop it too.

## Realtime publication (migration 019)

The `supabase_realtime` publication is part of this contract: the crew app holds live
`postgres_changes` subscriptions against it (`src/lib/db/realtime.ts`), so removing a
table from the publication silently kills a shipped feature. Realtime delivery is
RLS-scoped — subscribers only receive rows they can SELECT.

| Table | Crew subscription filter | Purpose |
|-------|--------------------------|---------|
| `rotations` | `user_id=eq.<self>` and `user_id=eq.<partner>` | Manager paint/auto-fill and partner changes appear on an open crew app without a sync cycle |
| `org_events` | `vessel_id=eq.<vessel>` | New/changed vessel events overlay live |
| `important_dates` | `user_id=eq.<self>` | Manager-authored dates (migration 018 RPCs) land live in the member's Settings |
| `rotation_acks` | manager-side: `user_id=eq.<member>` | Ack states update live on the manager's open views (migration 020) |
| `agreed_locks` | none (RLS limits it to the person and their partner) | Locks and unlocks appear on both partners' phones (migration 035, which adds it to the publication) |

Membership is codified idempotently in `migrations/019_realtime_publication.sql`
(`rotations` was originally added via the dashboard). Any new table that gains a crew
subscription must be added there, not via the dashboard.

---

## Columns safe to add or change without coordination

These columns exist on the tables above but are **not consumed cross-app**, and no function or trigger the other app relies on uses them. Postgres doesn't always stop you removing a column that a function uses, so search the migrations first. They can be added, modified, or removed without coordination between the crew app and management app:

### On crew-owned tables (management app does not read these)

| Table | Safe Columns | Reason |
|-------|-------------|--------|
| `rotations` | `timezone` | Not returned by `get_vessel_rotations` or used by name in manager RPCs. Undo (021) restores whole rows, so read that section before changing any `rotations` column |
| `profiles` | `default_timezone, created_at, updated_at` | Not in any lookup RPC return types |

### On management-owned tables (crew app does not read these)

| Table | Safe Columns | Reason |
|-------|-------------|--------|
| `org_events` | `event_type_id, created_by, created_at` | Not in crew app's `LocalOrgEvent` type (`updated_at` joined the read set 2026-06-11 for TOAST-02) |
| `org_event_types` | **entire table** | Crew app does not consume `org_event_types` |
| `vessels` | `imo_number` | Not in crew app vessel display |
| `organizations` | `created_at, updated_at, settings` | Not consumed by crew app |
| `crew_positions` | `org_id, created_at, updated_at` | Not in crew app position display |
| `crew_assignments` | `created_at, updated_at, created_by` | Not used in crew app assignment detection |

`rotation_audit` is **not** safe to change freely. The crew app doesn't read it, but Undo
depends on it (see "Batch saves and Undo").

---

## Manager-write columns (migration 009)

These columns were added to `rotations` by migration 009 for manager rotation writes. The crew app is not affected by their addition (default values preserve existing behavior):

| Column | Table | Default | Cross-app impact |
|--------|-------|---------|-----------------|
| `locked` | `rotations` | `false` | Crew app reads `locked` to display lock state in rotation UI — **crew app IS a reader of this column** (see row 2 of Management reads table above). From 031 only `manager_set_rotation_lock` changes it; direct writes never do (see "Locked and manager-scheduled rotations") |
| `created_via` | `rotations` | `'crew'` | Management app distinguishes crew-authored vs manager-authored rotations; crew app reads it since Phase 5 (2026-06-11) for manager attribution in DayPopup, the manager-locked calendar border, and TOAST-05 manager-rotation toasts. From 031 only the manager functions set `'manager'`; direct writes never change it |

---

## Change coordination policy

Before removing or renaming any column listed in the "Columns Read" sections above:

1. Open a coordination issue in both the crew app and management app repositories
2. Deploy the change to both apps in the same release window
3. Update this document to reflect the new column list
4. Tag a new version of `rotation-tracker-db` after the coordinated change

Adding new columns to tables listed above does **not** require coordination — new columns with defaults are backward-compatible. The exception is `rotations`: Undo needs updating too (see "Batch saves and Undo").

---

## Deferred index review (2026-07-04)

The performance advisor flags these indexes as unused (`idx_scan = 0`). They
are deliberately KEPT — usage stats reset on restarts and the app is young.
Revisit after ~30 days (early August 2026) and drop the ones still at zero:

`idx_org_events_dates`, `org_events_event_type_id_idx`, `org_events_vessel_id_idx`,
`idx_partnerships_email`, `idx_partnerships_invitee`, `idx_partnerships_inviter`,
`idx_partnerships_link_code`, `idx_partnerships_status`, `idx_rotations_is_projected`.

(The 7 `idx_*` duplicates of `*_idx` originals were dropped in migration 016.)

---

*Last updated: 2026-12-10*
*Schema repo: `rotation-tracker-db` (git submodule at `./db` in both apps)*
*Supabase project: `yuhdlfnvxhgeyemfmyjo.supabase.co`*
