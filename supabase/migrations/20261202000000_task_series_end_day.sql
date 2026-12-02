-- Repeating tasks can end on a chosen day ("Ngày kết thúc" in the task editor).
-- Occurrences are generated on the device, which stops after this day; the column is a backup.
alter table public.task_series
  add column end_day date;
