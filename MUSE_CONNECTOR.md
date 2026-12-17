# Muse connector

Muse is a parent's personal agent. With a **read** token it reads what that parent sees in
Mishkan. With a **full** token (0060) it can also act as that parent: create, edit, complete,
move, delete and restore items, see the history and undo. Full access is built in stages; what
each stage covers is in "Full access" below.

- Migrations: `supabase/migrations/0059_muse.sql` (read), `0060_muse_full.sql` (full, stage 1),
  `0061_muse_stage2.sql` (stage 2)
- Edge function: `supabase/functions/muse/index.ts`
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
| Item data (named values), tracker entries, prerequisites | — | stage 3 |
| Debts: new, edit, pay a month, skip a month, payments | `complete_item` pays a month | rest in stage 3 |
| Shopping: add, quantity, details, category, department, bought, remove, fixed list, merges, trips | `create_item`/`update_item` for fields | rest in stage 3 |
| Entities and domains: new, rename, profile, lists, order, delete | — | stage 3 |
| Attachments and entity pictures | — | stage 3, or an exception with a plan |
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

## Tests

- `src/lib/museTokens.test.ts`: token states, names, order, shape, day in the household zone.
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
