# Muse connector (read-only)

Muse is a parent's personal agent. This connector lets it **read** what that parent sees in
Mishkan. It cannot change anything.

- Migration: `supabase/migrations/0059_muse.sql`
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

## Tests

- `src/lib/museTokens.test.ts`: token states, names, order, shape, day in the household zone.
- SQL, on a local database built from every migration with Supabase's default grants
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
