-- =====================================================================
-- 0064 - A date with no time mode is "scheduled"
-- An item written with a due date (and maybe an hour) but no time mode,
-- as an API client (Muse) may send it, was saved with an empty time mode:
-- a task so saved counted as not complete and waited in "להשלמה" though
-- it has its day. On insert and on update, a due date with no time mode
-- now takes "scheduled", the mode a date means. Nothing else changes:
-- a time mode that is given stays as it is, and no other trigger is
-- touched (the Google calendar queue sees the item as the app writes it).
-- Runs first among the item's triggers (its name sorts first), so the
-- others, and is_complete, see the item with its mode.
-- Run once in the Supabase SQL editor, after 0063.
-- =====================================================================

create function public.items_dated_is_scheduled() returns trigger
language plpgsql set search_path = '' as $$
begin
  if new.due_date is not null and new.time_mode is null then
    new.time_mode := 'scheduled';
  end if;
  return new;
end $$;

create trigger items_0_dated_is_scheduled
  before insert or update of due_date, time_mode on public.items
  for each row execute function public.items_dated_is_scheduled();

-- Any item already saved that way takes its mode now.
update public.items
set time_mode = 'scheduled'
where due_date is not null and time_mode is null;
