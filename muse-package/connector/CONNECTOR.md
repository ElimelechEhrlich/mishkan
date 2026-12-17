# Mishkan

- `custom.mishkan` connects Muse to Mishkan, the family's household and family task app, through its Muse Edge Function. It authenticates with the registered `api_key` credential and calls only `klvcksqvhchbuuvjphyu.supabase.co`.

- A **read** key reads what the key owner sees. A **full** key also acts as the key owner in the app. Stage 1 (migration 0060) covers items, history and undo; stage 2 (migration 0061, commit 861eab1) covers reminders, repeats, occurrences and Google Calendar switches; stage 3 (migration 0062, commit f3eea16) covers debts, shopping, entities and domains, profile lists, item data, tracker entries and prerequisites; stage 4 (migration 0063, commit 4f49553, deployed 2026-12-17) covers attachments and entity pictures through a separate `muse-files` function. No file exception remains. The full contract lives in `MUSE_CONNECTOR.md` in the Mishkan repository; this doc is the operating summary.

- Use `~/workspace/custom-connectors/custom.mishkan/bin/mishkan.py` for every call. It posts one action and prints the JSON response. For writes it adds a `client_request_id` UUID when params omit one; pass your own in params when a retry must be idempotent.

- Treat every result as private family data. Share it only with the user, and only the parts the task needs.

## Connect

- Reuse these details to reconnect. The key itself is created in Mishkan under Settings, then "חיבור ל־Muse", choosing name, validity (30, 90 or 365 days) and permission: "גישה מלאה" (suggested by the setup guide, 90 days) or "קריאה בלבד". It is shown once.

```json
{
  "provider": "mishkan",
  "auth_scheme": "api_key",
  "placement": "bearer_header",
  "api_hosts": ["klvcksqvhchbuuvjphyu.supabase.co"]
}
```

- Prove access with a harmless read before relying on the connection in a new conversation.

```text
python3 ~/workspace/custom-connectors/custom.mishkan/bin/mishkan.py overview '{"limit": 5}'
```

- Verified against production on 2026-12-17 with a full key: create, edit, reminder, attachment upload and identical download, complete, reopen, history and delete on a marked test item, then deleted.

## Credentials

- The registered connection holds the credential. Helpers import `/opt/muse/skills/custom-connector-setup/bin/dynamic_credentials.py`, which returns an `hsurr:` surrogate and places it where the provider reads the key. Muse swaps in the real credential only on an approved request to a registered host.

- Never put a key, token, password or cookie in this doc, a helper, a command argument, an environment variable or a log. Never ask the user to paste one in chat.

- Keep redirects disabled on authenticated requests.

- On a 401 or 403, check the request first. Confirm that the helper attached the credential, that the host is registered and that the placement and scope match. A 403 `insufficient_scope` on a write usually means the connected key is still read-only.

- Only when a request that carried the credential is still rejected, or the user is replacing a read key with a full key, call `credentials.request_api_access` with the details above and `"reconnect": true`. The user first creates a fresh key in Mishkan, because a key is shown once and an expired or revoked key cannot be recovered.

## Reads

- `overview` with `limit` 0–50: today, overdue, next 7 days, awaiting-completion count, open shopping count. Read counts from the count fields, not capped lists. Mishkan uses Asia/Jerusalem.
- `list_items`: optional `kind`, `status` (`open`/`done`/`any`), `entity_id`, `domain_id`, `date_from`, `date_to`, `limit` up to 100, `offset`; page while `has_more`.
- `search_items`: `text` 2–100 characters, `limit` up to 50.
- `get_item`: `id`. Full item with notes, details, parent, children, reminders (recipients, `next_at`, `last_sent_at`), `snoozed_until`, `repeat`, `current_occurrence`, last 20 `occurrences`, `google` sync state, `in_calendar_feed`, debt details and `updated_at`.
- `list_entities`: visible entities with domains; `mine` marks the key owner's. Never guess an ID.
- `list_members`: household members with `id`, `name`, `role`, `has_login`, `mine`. Use for reminder recipients.
- `shopping_list`: open shopping items, optional `category`, `limit` up to 300.
- `list_history`: filters `item_id`, `entity_id`, `member_id`, `source` (`app`/`assistant`/`muse`/`system`), `action`, `date_from`, `date_to`, `limit` 1–100, `offset`. Entries carry `history_id`, who and when, before/after changes (sensitive text only as `changed: true`), `undoable` and the reason when not. History starts when migration 0060 ran and is kept a year.
- `list_deleted_items`: recently deleted items that `restore_item` can bring back.
- `list_departments`, `list_staples` (fixed list with merges), `get_entity` (`id`; profile, domains and lists, never the ID number or picture path, only `has_photo`). `get_item` also returns `data`, `tracker_entries` (last 60), `prerequisites` and debt `payments`.

## Writes (full key)

Every write needs `client_request_id` (the helper adds one). Replaying the same id returns the first answer with `replayed: true` and does nothing. Every successful write returns `history_id` for undo. Pass `expected_updated_at` from a fresh `get_item` on edits, moves, completion and deletion when the item may have changed; a stale value returns 409 `conflict`. Limits: 30 writes a minute, 60 calls a minute, body up to 64 KB, batch up to 50 actions.

Stage 1 actions:

- `create_item`: `kind` (`task` default, `goal`, `issue`, `note`, `question`, `tracker`, `appointment`), `fields` with `title` required (appointment needs `starts_at`), `force`. Same open title and kind returns 409 `duplicate_item` with `existing` unless `force: true`. A step is `create_item` with `parent_id`.
- `update_item`: `id`, `fields`, `expected_updated_at`. Settable fields include `title`, `notes`, `details`, `quantity`, `answer`, `is_value`, `time_mode`, `due_date`, `due_time`, `starts_at`, `duration_minutes`, `place_kind`, `place`, `meeting_url`, `with_whom`, `domain_id`, `entity_id`, `parent_id`, `shopping_category`, `tracker_unit`, `tracker_summary`, `in_main`. `null` clears a field where the app allows it.
- `move_item`: `id`, `fields` limited to `domain_id`, `entity_id`, `parent_id`, `in_main`.
- `complete_item` / `reopen_item`: the app's בוצע and back. A dated debt pays its month; a repeating item marks the current occurrence.
- `delete_item` / `restore_item`: delete as the app does; the item and everything hanging on it stay restorable from history for a year.
- `duplicate_item`, `convert_item` (`id`, `kind`, plus conversion params) with the app's rules.
- `undo_action`: `history_id`, or `last: true`. Only the key owner's own actions, and only while every touched row is still exactly as the action left it; otherwise 409 `conflict`. Undoing an undo is redo. An attachment deleted in the app cannot be brought back (the app removes its file at once); one deleted through Muse can, for 30 days (see stage 4).
- `batch`: `actions` of 1–50 `{action, params}`; each runs on its own and reports its own result.

Stage 2 actions:

- `add_reminder` / `update_reminder` / `delete_reminder`: `item_id` or reminder `id`, plus `reminder` fields (`rule` `at`/`before`/`day`/`repeat`, `at`, `minutes_before`, `days_before`, `at_time`, `every`, `unit`, `until`, `member_ids`). Omitted fields take the app's defaults: before the hour when the item has one, on the day at 09:00 when it has only a date, otherwise the next whole hour. `member_ids` are recipients from `list_members`, this household only; `null` is the household default.
- `snooze_reminder`: `item_id`, `choice` (`minutes10`, `minutes30`, `hour1`, `hours3`, `tomorrow` = tomorrow 09:00) or `until` within 30 days. Per parent only; the item's date does not change. `cancel_snooze` removes it.
- `set_repeat` / `stop_repeat` / `resume_repeat`: whole-series rule (`unit`, `every`, `starts_on`, `times`, `weekdays`, `from_kind`, `end_kind`, `end_count`, `end_until`, `tracker_closes`).
- Occurrences are named by their original day in the series, `on_date` = `current_occurrence.original_date`. Only the occurrence due now can be acted on, as in the app; another day returns 409 `not_current_occurrence` with `current_occurrence`. `complete_occurrence`, `skip_occurrence` (not done, series unchanged), `move_occurrence` (`to_date`, `to_time`; reminders and the Google event move with it), `unmark_occurrence`, `unmove_occurrence`. Every answer returns `current_occurrence`, `repeat` and recent `occurrences`.
- `set_google_calendar`: `item_id`, `on`. Exactly the item page switch, with the app's existing sync logic unchanged: an appointment is in unless taken out; another item enters when marked and needs a reminder, added at its hour or on the day at 09:00 when it has only a date; no date and no time returns 409 `needs_reminder`. Unmarking keeps reminders. 409 `google_not_connected` or `personal_not_synced` when applicable. Changes reach Google within about a minute; immediate sync is not available through the API.
- `set_calendar_feed`: `item_id`, `on`, for the key owner's personal calendar link.
- `create_appointment_series`: `fields`, `unit`, `every`, `count` 2–500.

All stage 2 actions are recorded in history and undoable through `undo_action`, including reminder snoozes.

Stage 3 actions (answers carry `row` and `table`; only fields the app itself sets are accepted, anything else is 400):

- Debts: `create_debt` (`counterparty`, `amount`, `direction`, `domain_id`/`entity_id`, `force`; same open debt is 409 `duplicate_item`), `update_debt` (`item_id`, `fields`: `amount`, `counterparty`, `direction`, `important`, `monthly_amount`, `monthly_day`, `plan_starts`, `repay_total`), `pay_debt_month`, `skip_debt_month`, `add_debt_payment` (`item_id`, `fields`: `amount`, `paid_on`, `for_month`, `skipped`, `note`), `delete_debt_payment` (`id`), `close_debt`, `reopen_debt`.
- Shopping: `add_shopping_items` (`domain_id` of a shopping domain, `category`, `items` 1–50 of `{title, quantity, details}`); edit with `update_item`, bought with `complete_item`, remove with `delete_item`. `choose_department` (`title`, `department_id`, null for the app's guess), `add_department` / `rename_department` / `delete_department`, `order_departments` (`ids` in order), `rename_staple` / `delete_staple`, `merge_staples` (`keep_id`, `drop_id`), `unmerge_staple` (`merge_id`), `mark_staples_apart` (`pair_key`), `create_shopping_run` (`category`, `private`).
- Entities and domains: `create_entity` / `update_entity` (`fields`: `kind` on create only, `name`, `notes`, `birth_date`, `born_after_sunset`, `wedding_date`, `wedding_after_sunset`, `avatar_emoji`, `position`, `sort_order`; never an ID number), `create_domain` (`entity_id`, `fields`: `name`, `icon`, `role`, `sort_order`), `update_domain` (`id`, `fields`: `name`, `icon`, `sort_order`). Birthday and wedding events refresh when the profile is opened in the app.
- `delete_entity` / `delete_domain` need `confirm: true`. Without it: 400 `confirm_required` with `would` (what would be deleted, how many items move to להשלמה). With it: `did`. Undo restores the entity or domain exactly, with domains, lists and item places. Always show the user the `would` preview and get explicit approval before sending `confirm: true`.
- Profile lists: `create_list` (`entity_id`, `fields.title`), `delete_list`, `add_list_value` (`list_id`, `fields.value`), `delete_list_value`.
- Item details: `add_item_data` / `update_item_data` / `delete_item_data` / `move_item_data` (`step` -1 or 1), `add_tracker_entry` / `update_tracker_entry` / `delete_tracker_entry` (`fields`: `on_date`, `value`, `note`), `add_condition` (`fields.description`), `add_dependency` (`fields.depends_on_item_id`, must be visible), `set_condition_met` (`fields.is_met`), `delete_prerequisite`.

All stage 3 actions are recorded in history and undoable through `undo_action`.

Stage 4 actions (files, through `muse-files`; the helper routes them and keeps signed URLs out of its output):

- `get_item` returns `attachments` (`id`, `file_name`, `content_type`, `size`, `uploaded_at`, `uploaded_by`); `get_entity` returns `has_photo`. Storage paths are never returned.
- Download (read or full key): `get_attachment_url` (`id`) and `get_entity_picture_url` (`entity_id`) return a signed URL for one file, valid 5 minutes. Prefer the helper commands, which save the file without printing the URL:
  `python3 ~/workspace/custom-connectors/custom.mishkan/bin/mishkan.py download_attachment <attachment_id> <output-file>`
  `python3 ~/workspace/custom-connectors/custom.mishkan/bin/mishkan.py download_picture <entity_id> <output-file>`
- Upload (full key): `create_attachment_upload` (`item_id`, `file_name`, `content_type`, `size`) then PUT the bytes to the returned signed URL, then `complete_attachment_upload` (`upload_id`) within 30 minutes. Same for pictures with `create_picture_upload` (`entity_id`, `content_type: image/jpeg`, `size`, optional `file_name`) and `complete_picture_upload`. Prefer the helper commands, which run the whole flow:
  `python3 ~/workspace/custom-connectors/custom.mishkan/bin/mishkan.py upload_attachment <item_id> <file>`
  `python3 ~/workspace/custom-connectors/custom.mishkan/bin/mishkan.py upload_picture <entity_id> <image>` (the helper converts to a 320×320 JPEG, as the app does in the browser; the server does not shrink)
- Delete (full key): `delete_attachment` (`id`), `delete_entity_picture` (`entity_id`). Through Muse the file is kept 30 days, so undo restores it; undo of an upload removes it; undo of a picture replacement restores the previous picture or emoji. After 30 days, or if deleted in the app, undo answers 403 `not_undoable`.
- App rules kept: attachments have no type or count limit, size 1 byte–50 MB (413 `file_too_large` above); only the last part of the file name is kept; entity pictures must be real JPEGs, checked by content. An unfinished upload is invisible and its file is purged after 3 hours. Errors add 409 `upload_missing` and `upload_expired`.

## Recover from errors

- 400 `invalid_params`: unknown or wrong parameter; `message` names it. Fix and do not retry unchanged.
- 400 `rejected`: an app rule refused the write; `message` says which.
- 401: key missing, wrong, revoked or expired. 403 `insufficient_scope`: write with a read key. Follow credential recovery above.
- 403 `not_undoable`: `reason` says why.
- 404: item does not exist or is not visible to the key owner; the two are not distinguished. Do not probe for hidden items.
- 409 `conflict`, `duplicate_item`, `not_current_occurrence`, `needs_reminder`, `google_not_connected`, `personal_not_synced`: read the body, refresh the item, and decide with the user when the choice is theirs.
- 413: body too large. 429: wait for `Retry-After`.

## Limits and pending stages

- The key sees shared spaces and the key owner's personal space only, never the other parent's personal space or another household. Storage paths, push data, Google connection data, assistant conversations and secrets are never returned.
- ID numbers are never read or written through the API, and history hides them even when edited in the app.
- Exceptions: Hebrew-date repeats are readable but not settable; "this occurrence and the next" editing does not exist in the model; steps have no order field; there is no assignee field; tokens, account, push, Google connection, assistant chat and member removal are never exposed.

## Related skills

- [Mishkan Home](~/workspace/custom-skills/mishkan_home/SKILL.md)

- Use `muse.skill_search` to find other skills and `muse.connector_search` to find other connectors.
