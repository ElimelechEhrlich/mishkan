# Muse connector

Muse is a parent's personal agent. With a **read** token it reads what that parent sees in
Mishkan. With a **full** token (0060) it can also act as that parent: create, edit, complete,
move, delete and restore items, see the history and undo. Full access is built in stages; what
each stage covers is in "Full access" below.

- Migrations: `supabase/migrations/0059_muse.sql` (read), `0060_muse_full.sql` (full, stage 1),
  `0061_muse_stage2.sql` (stage 2), `0062_muse_stage3.sql` (stage 3), `0063_muse_files.sql`
  (stage 4: attachments and entity pictures)
- Edge functions: `supabase/functions/muse/index.ts`; for files, `supabase/functions/muse-files/index.ts`
- Settings UI: Settings → "חיבור ל־Muse" (`/settings#muse`, `MuseCard`)

## Architecture

```
Muse ──POST + Bearer token──▶ edge function `muse` ──anon key, rpc──▶ muse_call(token, action, params)
                              (method, size, JSON shape)               (auth, limit, privacy, reads)
```

- **The token is the only key.** A parent makes it in the settings (`create_muse_token`). It is
  `mishkan_` + 64 hex letters (32 random bytes from `gen_random_bytes`). It is shown once; the
  database keeps only its SHA-256 (`muse_tokens.token_hash`).
- **Everything is checked in the database**, in `muse_call`, as the calendar feed does (0043):
  the token's hash is looked up; revoked, expired, scope other than `read`, or a member no longer
  in the household → refused. The parent (`member_id`) and the household come **only from the
  token row**; nothing the caller sends can name a member, a household or a user.
- **No service role key.** The function calls `muse_call` with the anon key. `muse_call` is
  `security definer` and is the only Muse function `anon` may run; every helper and the token
  table are closed to `anon` and `authenticated`. Without a valid token it returns nothing.
- **Privacy is enforced in every read** by `muse_items(household, member)`, which repeats the
  rule of the items policy (`items_all`, 0040): an item with a domain is seen when its domain's
  entity is seen; one without a domain when it has no entity or its entity is seen; a personal
  entity is seen only by its owner. Hidden steps are left out, as in the app. Entities and
  domains use the same rule (`muse_entity_seen`).
- **Never returned:** attachments, push subscriptions, Google connection data, the assistant's
  conversation, calendar codes, invite codes, ID numbers, birth dates, avatars, token hashes or
  any secret.
- **No writes to family data.** The only write is to the token's own row: `last_used_at` and the
  per-minute counter.
- **Limits:** body up to 8 KB; 60 calls per minute per token (429 with `Retry-After`); at most 5
  live tokens per parent; a token lives 1 to 365 days (the UI offers 30, 90 or 365); result
  sizes are capped per action (below).
- **Time zone:** the household time zone is `Asia/Jerusalem` (the app has no other). Dates such as
  "today" and "overdue" are computed in it, and every response says so.

### Deploying

1. Run `0059_muse.sql` once in the Supabase SQL editor (after 0058).
2. Publish the edge function `muse` from `supabase/functions/muse/index.ts`, and turn
   **Verify JWT off** for it (Muse sends its own token, not a Supabase login; the function checks
   it). It needs no secrets of its own: it reads `SUPABASE_URL` and `SUPABASE_ANON_KEY`, which
   Supabase provides.
3. The settings card ships with the app (Vercel, from `main`).

### Making and revoking a token

- Settings → "חיבור ל־Muse": choose a name and a validity (30 days, 90 days, a year) →
  "יצירת מפתח". The token appears once with a copy button and a warning. Copy it and give it to
  Muse over a secure channel only. "סיימתי" hides it for good.
- The list shows each token's name, until when it is valid, when it was made and last used.
  "ביטול" (tap twice) revokes it at once; the next call with it gets 401.
- Each parent sees and revokes only their own tokens.

## API

```
POST https://klvcksqvhchbuuvjphyu.supabase.co/functions/v1/muse
Authorization: Bearer <token>
Content-Type: application/json

{ "action": "<action>", "params": { ... } }
```

`params` may be left out (same as `{}`). Unknown keys in the body or in `params` are refused
(400), so a typo is never silently ignored.

### Success

```json
{
  "action": "overview",
  "timezone": "Asia/Jerusalem",
  "generated_at": "2026-12-17T13:07:37.668+02:00",
  "today": "2026-12-17",
  "data": { ... }
}
```

### Errors

Writes add 403 `insufficient_scope` (read token), 403 `not_undoable`, 409 `conflict`,
409 `duplicate_item`, and 400 `rejected` (a rule of the app refused it; `message` says which).


| Status | `error` | When |
| --- | --- | --- |
| 400 | `invalid_json`, `invalid_request` | The body is not a JSON object with `action` (and `params`) |
| 400 | `invalid_params` | A parameter is unknown or wrong; `message` names it |
| 400 | `unknown_action` | Not one of the actions below (every write is refused here); `actions` lists them |
| 401 | `invalid_token` | Missing, malformed, unknown or revoked token |
| 401 | `token_expired` | The token's time ended |
| 403 | `insufficient_scope` | The token is not a `read` token |
| 404 | `not_found` | `get_item`: no such item, or the parent may not see it (the same answer) |
| 405 | `method_not_allowed` | Not POST |
| 413 | `request_too_large` | Body over 8 KB |
| 429 | `rate_limited` | Over 60 calls in a minute; `retry_after` seconds, also in `Retry-After` |
| 500 | `server_error` | Anything else; no details are sent |

### Item summary

Lists return items in this short form. Field names are stable.

| Field | Type | Notes |
| --- | --- | --- |
| `id` | uuid | |
| `title` | string | |
| `kind` | string | `task`, `goal`, `issue`, `note`, `debt`, `missing_item`, `shopping_run`, `question`, `tracker`, `appointment` |
| `status` | string | `open` or `done` |
| `time_mode` | string or null | `scheduled`, `recurring`, `urgent`, `anytime`, `waiting`, `someday` |
| `urgent` | boolean | Open and marked urgent |
| `due_date` | date or null | `YYYY-MM-DD`; for an appointment, its day |
| `due_time` | string or null | `HH:MM` |
| `starts_at` | timestamp or null | Appointments; ISO 8601 with offset |
| `overdue` | boolean | Open, its own date passed (not appointments or issues) |
| `is_complete` | boolean | False while it waits to be completed (no domain or no time yet) |
| `parent_id` | uuid or null | The goal or issue of a step |
| `entity_id`, `entity_name` | uuid, string or null | Whose it is (the domain's entity, or the item's own) |
| `domain_id`, `domain_name` | uuid, string or null | |
| `completed_at` | timestamp or null | |

### Actions

#### `overview`

What matters now, computed in the household time zone with the same rule as the Today screen
and the morning summary (`agenda_rows`, 0045), over what the parent may see.

Params: `limit` (0–50, default 20): how many items each list shows. Counts are always whole.

```json
{
  "today": { "count": 3, "due_today_count": 2, "urgent_count": 1, "items": [summary] },
  "overdue": { "count": 1, "items": [summary] },
  "next_7_days": { "count": 1, "items": [summary + "day": "YYYY-MM-DD"] },
  "awaiting_completion_count": 2,
  "shopping_open_count": 2
}
```

- `today`: due today or urgent (not late). Urgent items come first.
- `overdue`: past their day (a goal also past its target). Appointments that passed are not
  counted as late, as in the app.
- `next_7_days`: the seven days after today, each item on the day it comes.
- `awaiting_completion_count`: open items not yet complete, as "להשלמה" lists them (a step
  without a domain waits with its goal and is not counted alone).
- `shopping_open_count`: open shopping items.

#### `list_items`

Params (all optional):

| Param | Type | Default |
| --- | --- | --- |
| `kind` | one of the kinds above | any |
| `status` | `open`, `done`, `any` | `open` |
| `entity_id`, `domain_id` | uuid | any |
| `date_from`, `date_to` | `YYYY-MM-DD`, on `due_date`, inclusive | none |
| `limit` | 1–100 | 50 |
| `offset` | 0–10000 | 0 |

Order (stable): open before done; urgent first; by due date, then hour (undated last); then
completion time (newest first), creation time and id.

```json
{ "items": [summary], "limit": 50, "offset": 0, "has_more": false }
```

#### `search_items`

Params: `text` (2–100 characters, required), `limit` (1–50, default 20). Searches title, notes,
details and answer, case-insensitive; `%` and `_` are taken literally. Open items first, then
title matches, by due date.

```json
{ "items": [summary], "limit": 20, "has_more": false }
```

#### `get_item`

Params: `id` (uuid, required). The full item, if the parent may see it:

summary fields, plus `notes`, `details`, `quantity`, `answer`, `is_value`, `shopping_category`,
`place_kind`, `place`, `with_whom`, `duration_minutes`, `tracker_unit`, `created_at`,
`parent` (summary or null), `children` (summaries of its steps, questions and trackers that the
parent may see, up to 100), `reminders` (`rule`, `at`, `minutes_before`, `days_before`,
`at_time`, `every`, `unit`, `until`, `next_at`), and `debt` (`amount`, `counterparty`,
`direction`, `important`, `monthly_amount`, `monthly_day`, or null).

#### `list_entities`

No params. The entities the parent may see, each with its domains:

```json
{ "entities": [
  { "id": "...", "name": "הבית", "kind": "home", "mine": false,
    "domains": [{ "id": "...", "name": "קניות", "role": "shopping" }] }
] }
```

`kind`: `parent`, `personal`, `child`, `home`, `couple`, `circle`. `mine`: the entity is the
token owner's (their personal or parent entity). `role`: `regular`, `shopping`, `debts`.

#### `shopping_list`

Params: `category` (`food`, `clothing`, `urgent`, `planned`; optional), `limit` (1–300,
default 200). Open shopping items, by category, department order and name:

```json
{ "items": [
  { "id": "...", "title": "חלב", "quantity": "3", "details": "1%", "category": "food",
    "department": "מוצרי חלב", "department_position": 3, "entity_name": "הבית",
    "domain_name": "קניות", "in_run": false, "created_at": "..." }
], "limit": 200, "has_more": false }
```

`department` is the one chosen for that name in the app; null when none was chosen (the app
then guesses by the name, on the phone).

### Examples

```bash
curl -s -X POST "https://klvcksqvhchbuuvjphyu.supabase.co/functions/v1/muse" \
  -H "Authorization: Bearer $MUSE_TOKEN" -H "Content-Type: application/json" \
  -d '{"action":"overview"}'

curl -s -X POST "https://klvcksqvhchbuuvjphyu.supabase.co/functions/v1/muse" \
  -H "Authorization: Bearer $MUSE_TOKEN" -H "Content-Type: application/json" \
  -d '{"action":"list_items","params":{"status":"open","date_from":"2026-12-17","date_to":"2026-12-24","limit":20}}'

curl -s -X POST "https://klvcksqvhchbuuvjphyu.supabase.co/functions/v1/muse" \
  -H "Authorization: Bearer $MUSE_TOKEN" -H "Content-Type: application/json" \
  -d '{"action":"get_item","params":{"id":"<item id>"}}'
```

## Full access (stage 1: items, history, undo)

### How a write works

- The token must be `full` (chosen when it is made; the default is read only). A write with a
  read token gets 403 `insufficient_scope`.
- **Muse acts as the token's parent.** `muse_call` sets the parent's identity for the
  transaction (`request.jwt.claims`), so every trigger and rule of the app runs exactly as when
  the parent acts in the app: Google Calendar sync, reminders of appointments, shopping lists,
  goals and steps. Where Muse writes a table directly (as the app does), visibility is checked
  with the app's own `can_see_item` / `can_see_domain` / `can_see_entity` before and after;
  where the app uses a database function (`close_item`, `mark_occurrence`, `convert_item`,
  `duplicate_item`, `create_appointments`, `pay_debt_month`), Muse calls the same function.
  The other parent's personal space and other households answer 404, the same as a missing id.
- **`client_request_id`** (1–100 characters, in the body or in `params`) is required on every
  write. The same id again returns the first answer with `"replayed": true` and does nothing.
  Kept 30 days.
- **`expected_updated_at`** (optional, on edits, moves, completion, deletion): when the item
  changed after it, 409 `conflict` with its `updated_at`. Every write answer and `get_item`
  return `updated_at`.
- **Limits:** 30 writes a minute per token (429), besides the 60 calls a minute; a body up to
  64 KB; a batch of up to 50 actions.
- Every successful write answers with `history_id` (its entry in the history, for undo).

Write answer:

```json
{ "action": "update_item", "timezone": "Asia/Jerusalem", "generated_at": "...", "today": "...",
  "replayed": false, "history_id": "123456789", "data": { "item": { ...summary, "updated_at": "...",
  "notes": "...", "details": "...", "quantity": null, "answer": null, "is_value": false,
  "in_main": false, "place_kind": null, "place": null, "meeting_url": null, "with_whom": null,
  "duration_minutes": null, "tracker_unit": null, "tracker_summary": "sum",
  "shopping_category": null } } }
```

### Item fields Muse may set

`title`, `notes`, `details`, `quantity`, `answer`, `is_value`, `time_mode`, `due_date`,
`due_time`, `starts_at`, `duration_minutes`, `place_kind`, `place`, `meeting_url`, `with_whom`,
`domain_id`, `entity_id`, `parent_id`, `shopping_category`, `tracker_unit`, `tracker_summary`,
`in_main`. `null` clears a field (where the app allows it; otherwise its rule refuses with 400
`rejected`). Any other field is refused (400). The kind changes only through `convert_item`, the
status only through `complete_item` / `reopen_item`.

### Write actions

| Action | Params | Does |
| --- | --- | --- |
| `create_item` | `kind` (`task` default, `goal`, `issue`, `note`, `question`, `tracker`, `appointment`), `fields` (`title` required; an appointment needs `starts_at`), `force` | Makes it as the app does (an appointment through `create_appointments`). The same title open, same kind, visible → 409 `duplicate_item` with `existing`, unless `force: true`. |
| `update_item` | `id`, `fields`, `expected_updated_at` | Sets the fields; answers the whole item. |
| `move_item` | `id`, `fields` (only `domain_id`, `entity_id`, `parent_id`, `in_main`), `expected_updated_at` | Moves between domains, entities and parents. |
| `complete_item` | `id`, `expected_updated_at` | The app's "בוצע": a debt with a date pays its month; a repeating item marks today's occurrence (or closes when it has no date); anything else is done. Answers `occurrence_id` when one was marked. |
| `reopen_item` | `id`, `expected_updated_at` | Back to open. |
| `delete_item` | `id`, `expected_updated_at` | Deletes as the app does; the item and all that hangs on it stay in the history a year, so `restore_item` brings it back whole. |
| `restore_item` | `id` | Brings back a deleted item (the last deletion of it). |
| `duplicate_item` | `id` | The app's "שכפול". |
| `convert_item` | `id`, `kind`, `detach_steps`, `category`, `amount`, `counterparty`, `direction`, `starts_at`, `expected_updated_at` | The app's conversion, with its rules. |
| `undo_action` | `history_id`, or `last: true` | Undoes a whole action (see below). |
| `batch` | `actions`: 1–50 of `{ "action", "params" }` | Each runs on its own; `results` has `index`, `action`, `status`, `body` for each, with `succeeded` and `failed`. A failed one leaves nothing behind; the others stay. |

New reads: `list_members` (`id`, `name`, `role`, `has_login`, `mine`), `list_history`,
`list_deleted_items` (`limit`).

### History

From the moment 0060 ran, every change to items and to what hangs on them (reminders,
repeats, occurrences, debt details and payments, item data, tracker entries, prerequisites,
calendar choices, completions, attachments) is kept with the row before and after: from the
app, the assistant (`assistant`, known by its server client), Muse (`muse`) or the server
(`system`, such as the daily roll of repeating items). One action is one entry
(one transaction). Kept a year. Nothing before 0060 is in it (`history_since` says from when).
Keeping history never blocks a save: if writing it fails, the save goes through and a warning
goes to the database log.

`list_history` params: `item_id`, `entity_id`, `member_id`, `source` (`app`, `assistant`,
`muse`, `system`), `action`, `date_from`, `date_to`, `limit` (1–100, default 30), `offset`.
Each entry: `history_id`, `at`, `member_id`, `member_name`, `source`, `action` (the Muse action,
or `create`, `update`, `complete`, `reopen`, `delete`, `occurrence`, `undo`), `undo_of`, `rows`
(`table`, `op`, `item_id`, `title`, `changes` with `before`/`after` per field; notes, details,
answers, values and labels show only `{"changed": true}`), `undoable`, `not_undoable_reason`.
The history follows the item's visibility: an entry shows only rows of items the parent may see
(as they were before and after).

### Undo

`undo_action` puts every row the action touched back as it was before it:

- Only the parent's own actions (from the app, the assistant or Muse). Actions of the other
  parent or of the server are listed but not undoable (`made by someone else or by the server`).
- Only when every row is still exactly as the action left it; otherwise 409 `conflict` with
  `changed` (which rows and fields changed since). Nothing is changed then.
- After undoing, every row is checked to be exactly as before; if the app's rules changed
  anything on the way, nothing is kept and the answer is 409.
- An undo is itself an entry (`action: "undo_action"`, `undo_of`), so undoing it is redo.
- A creation undone is deleted (and can be restored); an edit gets its fields back; done goes
  back to open; a deletion comes back with everything that hung on it; a marked occurrence is
  unmarked; a debt payment is removed.
- Not undoable: an action that deleted an attachment (its file may be gone).

### Mapping of the app's actions

| In the app | API | |
| --- | --- | --- |
| New task / goal / issue / note / value / tracker / question | `create_item` | stage 1 |
| New appointment (one) | `create_item` kind `appointment` | stage 1 |
| Appointment series | `create_appointment_series` | stage 2 |
| Edit title, notes, details, date, hour, urgency, time mode, place, with whom | `update_item` | stage 1 |
| Move between entity / domain / goal, "בראשי עם כולם" | `move_item` | stage 1 |
| בוצע / back to open | `complete_item` / `reopen_item` | stage 1 |
| Delete / (new) restore | `delete_item` / `restore_item` | stage 1 |
| שכפול | `duplicate_item` | stage 1 |
| Convert to another kind | `convert_item` | stage 1 |
| Undo after בוצע | `undo_action` | stage 1 |
| Steps: add | `create_item` with `parent_id` | stage 1 |
| Steps: order | — | exception: the model has no order field for steps (the app lists them by date) |
| Reminders: add, edit, delete, recipients; snooze and cancel | `add_reminder`, `update_reminder`, `delete_reminder`, `snooze_reminder`, `cancel_snooze` | stage 2 |
| Repeats: set, stop, resume; occurrence done, skip, move, take back | `set_repeat`, `stop_repeat`, `resume_repeat`, `complete_occurrence`, `skip_occurrence`, `move_occurrence`, `unmark_occurrence`, `unmove_occurrence` | stage 2 |
| Repeat on a Hebrew date | — | exception: the civil dates are worked out by the app's Hebrew calendar; Muse can read it (`repeat.hebrew`) |
| Edit "this occurrence and the next" | — | exception: the model has one rule per series; only the occurrence due now can be moved, or the whole series changed |
| Google Calendar: mark / unmark an item, sync state; personal calendar link | `set_google_calendar`, `get_item.google`; `set_calendar_feed` | stage 2 |
| Google "send now" | — | exception: it needs the parent's own sign-in; the minute job sends every change within a minute |
| Item data (named values, order), tracker entries, prerequisites | `add_item_data` … `move_item_data`, `add_tracker_entry` …, `add_condition`, `add_dependency`, `set_condition_met`, `delete_prerequisite` | stage 3 |
| Debts: new, edit, plan, pay a month, skip a month, payments, close, reopen | `create_debt`, `update_debt`, `pay_debt_month`, `skip_debt_month`, `add_debt_payment`, `delete_debt_payment`, `close_debt`, `reopen_debt` | stage 3 |
| Shopping: add, quantity, details, category, department, bought, remove, departments and their order, fixed list, merges, trips | `add_shopping_items`, `update_item`, `choose_department`, `complete_item`, `delete_item`, `add/rename/delete_department`, `order_departments`, `rename_staple`, `delete_staple`, `merge_staples`, `unmerge_staple`, `mark_staples_apart`, `create_shopping_run` | stage 3 |
| Entities and domains: new, rename, profile, lists and values, order, delete | `create_entity`, `update_entity`, `create_domain`, `update_domain`, `create_list`, `delete_list`, `add_list_value`, `delete_list_value`, `delete_entity`, `delete_domain` (with `confirm`) | stage 3 |
| ID number of an entity | — | exception: a government ID is never read or written through the API |
| Occasions (birthdays, anniversaries) made from a profile | — | exception: `sync_occasion` takes the Hebrew dates the app works out; the dates are set with `update_entity`, the occasion items follow when the parent opens the profile in the app |
| Attachments and entity pictures | `get_item` (`attachments`), `get_attachment_url`, `create_attachment_upload` + `complete_attachment_upload`, `delete_attachment`; `get_entity` (`has_photo`), `get_entity_picture_url`, `create_picture_upload` + `complete_picture_upload`, `delete_entity_picture` | stage 4, through the separate `muse-files` function (below) |
| Assignee ("אחראי") | — | exception: no such field in the model; who opened (`review_by`) is kept by the app, and reminder recipients come in stage 2 |
| Tokens, account and sign-in, push, Google connection, the assistant's chat, removing members | — | exception: never through the API, in any scope |

### Errors of writes

| Status | `error` | When |
| --- | --- | --- |
| 400 | `invalid_params` | A parameter, field or `client_request_id` is missing or wrong |
| 400 | `rejected` | A rule of the app refused it; `message` names it |
| 403 | `insufficient_scope` | A write with a read token |
| 403 | `not_undoable` | `reason` says why |
| 404 | `not_found` | No such item, or one the parent may not see (the same answer) |
| 409 | `conflict` | Changed since `expected_updated_at`, already done/open, or an undo whose rows changed since |
| 409 | `duplicate_item` | Same title open; `existing` is its summary; send `force: true` to make it anyway |
| 429 | `rate_limited` | Over 30 writes (or 60 calls) a minute |

### Examples

```bash
curl -s -X POST "https://klvcksqvhchbuuvjphyu.supabase.co/functions/v1/muse" \
  -H "Authorization: Bearer $MUSE_TOKEN" -H "Content-Type: application/json" \
  -d '{"action":"create_item","client_request_id":"5f1c...","params":{"kind":"task","fields":{"title":"להחליף נורה","domain_id":"<domain id>","time_mode":"scheduled","due_date":"2026-12-20"}}}'

curl -s -X POST "https://klvcksqvhchbuuvjphyu.supabase.co/functions/v1/muse" \
  -H "Authorization: Bearer $MUSE_TOKEN" -H "Content-Type: application/json" \
  -d '{"action":"update_item","client_request_id":"8a2d...","params":{"id":"<item id>","expected_updated_at":"<updated_at>","fields":{"due_time":"18:00","notes":null}}}'

curl -s -X POST "https://klvcksqvhchbuuvjphyu.supabase.co/functions/v1/muse" \
  -H "Authorization: Bearer $MUSE_TOKEN" -H "Content-Type: application/json" \
  -d '{"action":"undo_action","client_request_id":"c91e...","params":{"last":true}}'
```

### Making a full token

Settings → "חיבור ל־Muse" → name, validity, and under "הרשאה" choose "גישה מלאה" (the default
is "קריאה בלבד"). A warning explains what it allows. The list shows each token's scope.

## Full access (stage 2: reminders, repeats, Google Calendar)

Everything here runs through what the app already does, with no rule added: `item_reminders`
rows, `reminder_snoozes`, `save_repeat` / `stop_repeat` / `resume_repeat`, `mark_occurrence` /
`move_occurrence` / `unmark_occurrence`, `google_choices`, `calendar_items`,
`create_repeating_appointment`. **Google Calendar sync is not changed in any way**: Muse only
flips the same switches as the app, the database queues what changed as it does for the app, and
the minute job sends it (create, move, delete of events all follow the existing rules).

### Actions

| Action | Params | Does |
| --- | --- | --- |
| `add_reminder` | `item_id`, `reminder` (`rule`: `at`, `before`, `day`, `repeat`; `at`, `minutes_before`, `days_before`, `at_time`, `every`, `unit`, `until`, `member_ids`) | Adds a reminder. Fields left out take the app's defaults for a new reminder (`newDraft`): the rule is the first the app offers (before the hour when the item has one, on the day when it has only a day, otherwise at a time); "before" is at the hour, "day" is on the day at 09:00, "at" is on the item's day at its hour (or 09:00), or the next whole hour without a day. `member_ids` are the recipients (ids from `list_members`, this household only); `null` = the household's default. |
| `update_reminder` | `id`, `reminder` (any of the fields above) | Edits it; `null` clears a field. |
| `delete_reminder` | `id` | Deletes it. |
| `snooze_reminder` | `item_id`, `choice` (`minutes10`, `minutes30`, `hour1`, `hours3`, `tomorrow` = tomorrow 09:00) or `until` (within 30 days) | The app's "הזכר שוב": rings again for this parent alone. **The item's own date does not change.** |
| `cancel_snooze` | `item_id` | Cancels this parent's snooze. |
| `set_repeat` | `item_id`, `unit` (`day`, `week`, `month`, `year`), `every`, `starts_on`, `times` (`["08:00"]`), `weekdays` (0–6, weekly), `from_kind` (`schedule`, `completion`), `end_kind` (`never`, `count`, `until`), `end_count`, `end_until`, `tracker_closes` | Sets or changes the whole series, as the app. |
| `stop_repeat` / `resume_repeat` | `item_id` (resume: `end_kind`, `end_count`, `end_until`) | Stops or resumes the series. |
| `complete_occurrence` | `item_id`, `on_date` | Marks the occurrence done. |
| `skip_occurrence` | `item_id`, `on_date` | Skips it: not done, the rest of the series unchanged. |
| `move_occurrence` | `item_id`, `on_date`, `to_date`, `to_time` | Moves this occurrence only; its reminders and its Google event move with it (they follow the item's slot). |
| `unmark_occurrence` | `item_id`, `on_date` | Takes back a done or skipped occurrence. |
| `unmove_occurrence` | `item_id` | Takes back the last move (through the history, only if nothing changed since). |
| `set_google_calendar` | `item_id`, `on` | The item page's Google switch, exactly: an appointment is in unless taken out; another item goes in when marked and needs a reminder for that: when it has none, one at its hour is added, or on the day at 09:00 when it has only a day; without either, 409 `needs_reminder` (add one first, as the app opens the reminders). Unmarking keeps the reminders. 409 `google_not_connected`, 409 `personal_not_synced` (nothing in a personal space goes to Google). |
| `set_calendar_feed` | `item_id`, `on` | The parent's own calendar link (CalendarRow). |
| `create_appointment_series` | `fields` (`title`, `starts_at`, `domain_id` …), `unit`, `every`, `count` (2–500) | A repeating appointment, as the app makes one. |

**Occurrences are named by their day in the series** (`on_date` = `current_occurrence.original_date`,
the day before any move). The model acts on the occurrence due now, as the app does; another day
answers 409 `not_current_occurrence` with `current_occurrence`. Every answer returns
`current_occurrence` (`on_date`, `at_time`, `original_date`, `original_time`, `moved`), `repeat` and
the last `occurrences`, so Muse can see the series went on.

### `get_item` now also returns

`reminders` (`id`, `rule`, `at`, `minutes_before`, `days_before`, `at_time`, `every`, `unit`,
`until`, `member_ids`, `next_at`, `last_sent_at`), `snoozed_until` (this parent's), `repeat`,
`current_occurrence`, `occurrences` (last 20), `google` (`connected`, `choice`, `in_calendar`,
`personal`, `synced`, `events`: `event_id`, `key`, `dismissed`, `updated_at`), and
`in_calendar_feed`.

## Full access (stage 3: debts, shopping, entities and domains, item details)

Each action is what the app does, as the token's parent: the same rows, or the same database
function (`pay_debt_month`, `skip_debt_month`, `create_shopping_run`, `merge_staples`,
`unmerge_staple`, `order_shopping_departments`, `move_item_data`, `delete_entity`,
`delete_domain`). Plain row changes go through one checked path: only the columns the app sets
(`fields`; anything else → 400), and the row must be one the parent may see before and after
(items and what hangs on them by the item's visibility, entities, domains and lists by their
entity, shopping settings by household). The other parent's personal space answers 404.
Answers of these actions carry `row` (the row as saved) and `table`.

| Action | Params |
| --- | --- |
| `create_debt` | `counterparty`, `amount`, `direction`, `domain_id` / `entity_id`, `force` (same open debt → 409 `duplicate_item`) |
| `update_debt` | `item_id`, `fields`: `amount`, `counterparty`, `direction`, `important`, `monthly_amount`, `monthly_day`, `plan_starts`, `repay_total` |
| `pay_debt_month` / `skip_debt_month` | `item_id` (the app's "שולם החודש" / "דילוג על חודש") |
| `add_debt_payment` / `delete_debt_payment` | `item_id`, `fields`: `amount`, `paid_on`, `for_month`, `skipped`, `note` / `id` |
| `close_debt` / `reopen_debt` | `item_id` |
| `add_shopping_items` | `domain_id` (a shopping domain), `category` (`food`, `clothing`, `urgent`, `planned`), `items`: 1–50 of `{title, quantity, details}` |
| Edit quantity, details, category of a shopping item | `update_item` (`quantity`, `details`, `shopping_category`) |
| Bought / back to the list / remove | `complete_item` / `reopen_item` / `delete_item` |
| `choose_department` | `title`, `department_id` (null: back to the app's guess) |
| `add_department` / `rename_department` / `delete_department` | `fields.name` / `id`, `fields.name` / `id` |
| `order_departments` | `ids` in the new order |
| `rename_staple` / `delete_staple` | `id`, `fields.title` / `id` (the fixed list) |
| `merge_staples` / `unmerge_staple` / `mark_staples_apart` | `keep_id`, `drop_id` / `merge_id` / `pair_key` |
| `create_shopping_run` | `category`, `private` |
| `create_entity` / `update_entity` | `fields`: `kind`, `name`, `notes`, `birth_date`, `born_after_sunset`, `wedding_date`, `wedding_after_sunset`, `avatar_emoji`, `position`, `sort_order` / `id`, the same fields but `kind` |
| `delete_entity` / `delete_domain` | `id`, `confirm` (see below) |
| `create_domain` / `update_domain` | `entity_id`, `fields`: `name`, `icon`, `role`, `sort_order` / `id`, `fields`: `name`, `icon`, `sort_order` |
| `create_list` / `delete_list` / `add_list_value` / `delete_list_value` | profile lists: `entity_id`, `fields.title` / `id` / `list_id`, `fields.value` / `id` |
| `add_item_data` / `update_item_data` / `delete_item_data` / `move_item_data` | named values on an item: `item_id`, `fields`: `label`, `value` / `id`, `fields` / `id` / `id`, `step` (-1 or 1) |
| `add_tracker_entry` / `update_tracker_entry` / `delete_tracker_entry` | `item_id`, `fields`: `on_date`, `value`, `note` / `id`, `fields` / `id` |
| `add_condition` / `add_dependency` / `set_condition_met` / `delete_prerequisite` | `item_id`, `fields.description` / `item_id`, `fields.depends_on_item_id` (an item the parent sees) / `id`, `fields.is_met` / `id` |

**Deleting an entity or a domain** needs `confirm: true`. Without it the answer is 400
`confirm_required` with `would`: what would be deleted (domains, lists) and how many items would
move to "להשלמה" (the app's rule: items of a deleted domain lose their domain and wait to be
completed). With it, the answer has `did`. Both can be undone with `undo_action`: the entity, its
domains, lists and the items' places come back exactly (defaults the app makes for a new entity
take back their original ids).

New reads: `list_departments`, `list_staples` (with `merges`), `get_entity` (profile, domains and
lists; never the ID number or the picture's path, only `has_photo`). `get_item` now also returns
`data`, `tracker_entries` (last 60), `prerequisites` and `payments`.

ID numbers are never read or written through Muse. The history now also keeps entities,
domains, lists and their values, departments, chosen departments, the fixed list, its merges and
"not the same" pairs, so these actions show in `list_history` and can be undone.

## Full access (stage 4: attachments and entity pictures)

Files live in Storage, which opens only with a parent's sign-in or the service role key. A
separate edge function, `muse-files` (`POST /functions/v1/muse-files`, "Verify JWT" off), takes
the same Muse token and the same body (`action`, `params`, `client_request_id`). It first asks the
database (`muse_files_call`, which only the service role may run): the token (hash only, revoked
or expired → 401, scope, 60 calls a minute, counted also for URL requests), the write rules of
stages 1–3 (`client_request_id` required and replayed, 30 writes a minute, 409 on a conflict,
history with `source: muse`), and what the parent may see (`can_see_item` / `can_see_entity`: the
other parent's personal space and another household answer 404, exactly like an unknown id).
Only after a yes does the function touch Storage with the service role key, which stays on the
server and never appears in an answer, a log or the history. The database makes every storage
path (`{household}/{item}/{uuid}{ext}` and `{household}/{entity}/{uuid}.jpg`, as the app does);
paths never appear in an answer, `get_item`, `list_history` or `muse_requests` (a signed URL
carries the path, as every Storage URL does).

### The app's rules, kept

| Rule | The app | Muse |
| --- | --- | --- |
| Attachment type | any (the file picker has no filter) | any `type/subtype`; the stored file must have the declared type |
| Attachment size | the project's upload limit (50 MB) | declared size 1 byte – 50 MB (more → 413 `file_too_large`); the stored file must have exactly the declared size |
| Number of attachments | no limit | no limit |
| File name | kept as given | kept as given, but only its last part (no folders), no control characters, ≤ 200 characters |
| Stored file name | `{uuid}` + the name's extension, lower case | the same |
| Picture | shrunk in the browser to a 320×320 JPEG | must be a JPEG: `content_type` `image/jpeg` and the file's first bytes are checked (`FF D8 FF`); not shrunk on the server, so Muse should send what the app would (a small square JPEG) |
| Setting a picture | replaces the emoji and an older picture | the same (`avatar_emoji` cleared); the older file is kept 30 days for undo |
| Removing a picture | `avatar_path` and the emoji cleared | the same; the file is kept 30 days for undo |
| Deleting an attachment | row and file removed at once | row removed, the file kept 30 days, so `undo_action` brings it back |
| Deleting an item or an entity | as today | unchanged |

### Actions of `muse-files`

| Action | Scope | Params | Answer `data` |
| --- | --- | --- | --- |
| `get_attachment_url` | read | `id` | the attachment (below) + `url`, `expires_in_seconds` (300), `expires_at` |
| `get_entity_picture_url` | read | `entity_id` | `entity_id`, `content_type`, `size`, `url`, `expires_in_seconds`, `expires_at` |
| `create_attachment_upload` | full | `item_id`, `file_name`, `content_type`, `size` | `upload_id`, `complete_within_minutes` (30), `upload` |
| `complete_attachment_upload` | full | `upload_id` | `attachment`, `item` |
| `create_picture_upload` | full | `entity_id`, `content_type` (`image/jpeg`), `size`, `file_name` (optional) | as above |
| `complete_picture_upload` | full | `upload_id` | `entity_id`, `has_photo` |
| `delete_attachment` | full | `id` | `deleted`, `restore_until`, `item` |
| `delete_entity_picture` | full | `entity_id` | `entity_id`, `has_photo` (false), `restore_until` |

An attachment, in `get_item.attachments` and these answers: `id`, `item_id`, `file_name`,
`content_type`, `size`, `uploaded_at`, `uploaded_by` (the member, from the history or the file's
owner). A download URL works for 5 minutes and names the file for the browser; when it has
expired, Storage refuses it and a new one needs a new request (with the same checks).

### Uploading, in two steps

1. `create_attachment_upload` (or `create_picture_upload`) with the file's name, type and size.
   The answer has `upload_id` and `upload`: `{ method: "PUT", url, headers: { "Content-Type" },
   expires_in_seconds: 7200 }`. Storage fixes the upload URL's life at 2 hours; the upload itself
   must be completed within 30 minutes.
2. `PUT` the file's bytes, as they are, to `upload.url` with those headers. The URL writes one
   path only, once (no overwrite).
3. `complete_attachment_upload` (or `complete_picture_upload`) with `upload_id`. The database
   checks that the file is there (else 409 `upload_missing`), that its size and type are the
   declared ones (else 400 `rejected`), and that 30 minutes have not passed (else 409
   `upload_expired`), then adds the attachment row as the app does (or sets the picture). The
   same `client_request_id` again returns the first answer (`replayed: true`) with no second row;
   another request id for a completed upload → 409.

An upload never completed is not shown anywhere; after 3 hours (past the upload URL's life) its
file is removed. Files let go (deleted, replaced, or an upload undone) are removed 30 days later.
A cron job (`muse-files-purge`, hourly at :17) calls `muse-files` with `{"action": "purge"}`,
which needs no token and does only what `muse_files_purge` lists.

### Undo

- Undo of `complete_attachment_upload`: the attachment row goes; the file is let go (removed after
  30 days, so a redo still works).
- Undo of `delete_attachment`: the row comes back with the same file. If the file is gone (the
  30 days passed, or it was deleted in the app, which removes files at once) → 403
  `not_undoable`, "a deleted attachment's file is gone".
- Undo of `complete_picture_upload`: the earlier picture (or emoji) comes back, since its file was
  kept; if that file is gone → 403 `not_undoable`.
- Undo of `delete_entity_picture`: the picture comes back.

The history (`list_history`, undo conflicts) shows `storage_path` and `avatar_path` only as
`changed`, never their value, and never an entity's ID number.

### Errors

As in stages 1–3: 400 `invalid_params` / `rejected` / `unknown_action`, 401 `invalid_token` /
`token_expired`, 403 `insufficient_scope`, 404 `not_found`, 409 `conflict` / `upload_missing` /
`upload_expired`, 413 `file_too_large` (and `request_too_large` for a body over 64 KB), 429
`rate_limited` with `Retry-After`.

## Muse package (setup and signed automatic updates)

The public folder `muse-package/` holds what a family's Muse installs. Its purpose, stated the
same way in the app, the setup message, the README and the skill: Muse is the execution layer of
Mishkan, not a reminder service. It knows the home, holds the whole picture, decides with the
family what comes now, schedules against the real load, breaks down what is stuck, follows up to
closure and takes the load off the parents' heads. Files: the skill (`skill/SKILL.md`,
`skill/skill.yaml`), the connector (`connector/CONNECTOR.md`, `connector/connector.yaml`, the
helper `connector/bin/mishkan.py`, the verifier `connector/bin/verify_package.py`),
`SETUP_MESSAGE.md`, `README.md`, `signing-key.pem`, `manifest.json` and `manifest.sig`. No key,
secret or family data.

- **Manifest:** `https://raw.githubusercontent.com/ElimelechEhrlich/mishkan/main/muse-package/manifest.json`
  with `version`, `released_at`, `min_api_version`, `manifest_url`, every file with its path,
  `kind` (`code` for the two scripts, `doc` for the rest) and SHA-256, and `changelog` in plain
  Hebrew.
- **Signature (from 1.1.0):** `manifest.sig` is an Ed25519 signature over the exact bytes of
  `manifest.json`, made with Mishkan's private key. That key lives only on the owner's computer,
  encrypted with a passphrase, outside the repository and outside GitHub; `signing-key.pem` is
  its public half. Because the manifest holds every file's SHA-256, the one signature covers
  every file.
- **Updates are pulled, never pushed, and need no one's approval.** Each Muse checks the manifest
  at most once a day, downloads into a staging folder and runs its *installed* verifier against
  the key it *pinned* at installation (the setup message and the skill carry the key's
  fingerprint, the SHA-256 of `signing-key.pem`). Valid signature, matching hashes and the same
  key: it installs text and code on its own and says so in one line. Anything else: it installs
  nothing and stays on the previous version. An update cannot replace the pinned key. Key, memory
  and preferences are never touched.
- **From 1.0.0:** a Muse installed with 1.0.0 follows the 1.0.0 rules for this one update (texts
  on their own, code after the user's yes); from 1.1.0 on it pins the key whose fingerprint is
  written in the skill and installs only signed releases.
- **`overview` notice:** the `muse` function adds to every `overview` answer
  `muse_package: { latest_version, manifest_url }`. `latest_version` is read from the manifest
  (kept 10 minutes; `null` when GitHub cannot be read within 2 seconds). It is only a notice.
- **Setup in the app:** Settings → "חיבור ל־Muse" opens with "כדי שהבית יתנהל, ולא ינהל אתכם"
  (the purpose, three lines of what Muse carries, what stays private), a link to Muse on Google
  Play, three steps, a button that copies the setup message (the text between the `---` lines of
  `SETUP_MESSAGE.md`, read at build time, with no key in it), and "בדיקת חיבור", which says
  whether Muse has used the newest live token (`last_used_at`). A new token is offered as full
  access for 90 days.

### The signing key

- Made once, on the owner's computer: `node scripts/muse-package-sign.mjs --init`. It asks for a
  passphrase (12+ characters), writes the encrypted private key to
  `~/.mishkan/muse-package-signing-key.pem` (mode 600), writes `muse-package/signing-key.pem` and
  puts the fingerprint into `SETUP_MESSAGE.md` and the skill. It refuses to run when either key
  already exists.
- Never commit the private key, never paste it or its passphrase anywhere, never put it in
  GitHub Secrets (whoever controls the repository would then sign as Mishkan).
- Losing it means no family can be updated again without each one re-pinning a new key by hand;
  a leaked key means someone else can sign. Keep a backup (see `CURRENT_CONTEXT.md`).

### Publishing a new package version

1. Change the files under `muse-package/`.
2. `node scripts/muse-package-manifest.mjs --version <next> --note "מה השתפר, בעברית פשוטה"`.
3. On the computer that holds the key: `node scripts/muse-package-sign.mjs` (refreshes the hashes,
   asks for the passphrase, checks that the key matches `signing-key.pem`, writes `manifest.sig`
   and verifies it).
4. Push to `main`. CI runs `muse-package-manifest.mjs --check` (hashes, and from 1.1.0 a valid
   signature) and `muse-package-sign.mjs --self-test` (a throwaway key: a signed copy passes; a
   manifest, a text or the helper changed after signing, another key, or a swapped key are all
   refused, by Node and by the Python verifier). Within a day every Muse installs it.

## Tests

- `src/lib/museTokens.test.ts`: token states, names, order, shape, day in the household zone.
- `src/lib/museSetup.test.ts`: the setup message is the text between the dashes of
  `muse-package/SETUP_MESSAGE.md`, names the repository, carries the signing key's fingerprint
  and holds no key; the connection state
  (none, waiting, connected) follows the newest live token.
- `scripts/dev/muse-full.sql` (stage 1): scopes; `client_request_id` required and replayed;
  duplicate and `force`; create into the other parent's personal domain → 404; unknown field →
  400; a rule of the app → 400; appointment; update, stale `expected_updated_at` → 409, fresh →
  200, clearing a date; move into the parent's personal space and the other parent then gets 404
  on read and edit; complete, already done → 409, reopen, duplicate, convert; history of an item
  (actions, source, undoable); undo convert, the other parent's token cannot undo it (403), redo;
  undo after a later change → 409 with the changed fields; undo last; delete and restore with its
  reminder; deleted items listed; a batch with two failures out of three; an app edit is
  `source: app` and can be undone; the other parent's history hides this parent's personal
  items; 30 writes a minute → 429, reads still answer.
- `scripts/dev/muse-stage2.sql` (stage 2): the app's default reminder for a dated, a timed and an
  undated item; recipients, another household's member → 400; the other parent cannot edit or
  delete a reminder on this parent's personal item (404); snooze leaves the date, is per parent,
  can be undone and cancelled; a daily series: wrong day → 409 `not_current_occurrence`, done →
  next day, take back, skip, take back, move (the moved one keeps its day in the series), unmove,
  stop, resume; an appointment series; Google: not connected → 409, a dated item with no reminder
  gets one on the day at 09:00, a timed one at its hour, an undated one → 409 `needs_reminder`, a
  personal one → 409, unmark keeps reminders, an appointment in by default, out, undo; calendar
  link on and off, per parent. Stage 1 tests give the same output with 0061 applied.
- `scripts/dev/muse-stage3.sql` (stage 3): debts (create, same name → 409, plan, payment, pay a month
  and undo it, skip, delete a payment, close and reopen, into the other parent's personal domain →
  404, unknown field → 400); shopping (add with quantity and details, edit, department shows in the
  list, bought, fixed list rename, merge and unmerge, a new department, order, a trip); entities and
  domains (a child entity, no ID number → 400, rename, the other parent's personal entity → 404 to
  edit, to add a domain and to delete, a domain, a list and a value, item data and its order, a
  condition, a dependency on a hidden item → 404, condition met, a tracker entry, the history shows
  entities, delete a domain without and with confirm, items moved to complete, undo, delete an
  entity, undo it whole). Stage 1 and 2 tests and the read tests give the same output after 0062.
- `scripts/dev/muse-stage4.sql` (stage 4, `muse_files_call` with a simulated Storage): only
  `muse_call` open to `anon`, neither door helper to `authenticated`; file actions refused on the
  main door; missing, wrong, revoked and expired tokens → 401; read key → 403 on upload, delete
  and picture; upload path is the app's, never in an answer; another token cannot see the
  upload; complete before upload → 409, wrong size or type → 400, then 200; repeat with the same
  request id → replayed, no second row; a new id → 409; history `source: muse` and no path in
  `get_item` or `list_history`; read key downloads; the other parent's personal item and entity
  and another household → 404 on every action; too large → 413; missing size, empty name, bad
  type, unknown field, no request id, PNG picture → 400; a file name with folders keeps its last
  part; after 30 minutes → 409; delete keeps the file, undo brings the row back and purge keeps
  it, undo after the file is gone → 403; undo of an upload lets the file go, purge lists it after
  30 days with an upload never completed; a picture: set (emoji cleared), `get_entity.has_photo`,
  URL, replace (old kept), undo (old back), delete, delete again → 409, undo; 30 writes and 60
  calls a minute → 429. Stage 1, 2 and 3 tests give the same output after 0063; the read tests
  differ only by `get_item.attachments`.
- `scripts/dev/muse-privacy.sql` (read): with Supabase's default grants
  (`anon`/`authenticated` may run every new function unless revoked): two parents in one
  household and a third household; personal items, shopping and domain-less items of each
  parent; a hidden step; reminders; a chosen department. Checked: the other parent's personal
  space never appears (overview, lists, search, shopping, entities, `get_item` → 404, filters by
  their entity or domain → empty); the other household never appears; domain-less items follow
  the app (shared one seen by both, a personal one by its owner only); overview counts; limits,
  `has_more` and paging; every bad parameter → 400; write actions → 400; missing, wrong,
  malformed, revoked and expired tokens → 401; another scope → 403; the 61st call in a minute →
  429, and the next minute → 200; at most 5 live tokens; a parent cannot list or revoke the
  other's tokens; neither `authenticated` nor `anon` can read the table or run the helpers;
  `items` unchanged by every call.

## Known limits

- One time zone (`Asia/Jerusalem`), as everywhere in the app.
- `overview.awaiting_completion_count` counts the items "להשלמה" lists; the app's badge also
  adds reminders waiting for a date and late steps.
- A shopping item's department is returned only when it was chosen in the app.
- The rate limit is per token; a request with an unknown token is refused before any lookup
  work beyond one indexed hash match.
