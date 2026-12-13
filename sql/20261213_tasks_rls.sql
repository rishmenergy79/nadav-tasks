-- =====================================================================
-- Tasks apps (nadav-tasks + dror-tasks) · Row Level Security · 2026-12-13
-- Supabase project yajugfebxmehsiegoutp (shared with tofes-merkaz,
-- taom-techni and maintenance).
--
-- Both apps use the SAME tables: public.personal_tasks and
-- public.personal_task_push_subs. Nadav and Dror are separate auth users,
-- and every row carries user_id. The policies below are "each user sees
-- and changes only his own rows", which is correct for both apps at once.
-- Run this file ONCE for the project (it is identical in both repos).
--
-- Order: run STEP 0 alone first and read the result. Then run STEP 1.
-- STEP 1 runs in one transaction and aborts, changing nothing, if a row
-- would disappear from the apps (user_id NULL) or the column is not uuid.
-- Server code that uses the service_role key (Edge Functions such as
-- personal-task-reminders) bypasses RLS and is not affected.
-- =====================================================================

-- ---------------------------------------------------------------------
-- STEP 0 · READ-ONLY CHECKS (change nothing). Run these first.
-- ---------------------------------------------------------------------
-- 0a. Columns (user_id must exist and be uuid in both tables):
--   select table_name, column_name, data_type, column_default, is_nullable
--   from information_schema.columns
--   where table_schema = 'public'
--     and table_name in ('personal_tasks', 'personal_task_push_subs')
--   order by table_name, ordinal_position;
--
-- 0b. Is RLS on today, and which policies exist (any policy with
--     qual/with_check = 'true' lets every logged-in user see everything):
--   select tablename, rowsecurity from pg_tables
--   where schemaname = 'public' and tablename in ('personal_tasks', 'personal_task_push_subs');
--   select tablename, policyname, cmd, roles, qual, with_check from pg_policies
--   where schemaname = 'public' and tablename in ('personal_tasks', 'personal_task_push_subs');
--
-- 0c. Rows with NO owner. Under RLS these rows become invisible to both
--     apps (they are not deleted, but nobody can see or edit them).
--     Both numbers must be 0 before STEP 1 (STEP 1 refuses otherwise):
--   select 'personal_tasks' as tbl, count(*) filter (where user_id is null) as null_owner,
--          count(*) as total, count(distinct user_id) as owners
--   from public.personal_tasks
--   union all
--   select 'personal_task_push_subs', count(*) filter (where user_id is null),
--          count(*), count(distinct user_id)
--   from public.personal_task_push_subs;
--
-- 0d. Rows whose owner is not a real user (they would also vanish):
--   select 'personal_tasks' as tbl, user_id, count(*) from public.personal_tasks
--   where user_id is not null and user_id not in (select id from auth.users) group by 1, 2;
--
-- 0e. Who is who (to backfill):
--   select id, email, created_at from auth.users order by created_at;
--
-- BACKFILL, only if 0c shows NULL owners:
--   Look at the rows (select id, title, created_at from public.personal_tasks
--   where user_id is null) and decide whose they are, then e.g.:
--     update public.personal_tasks set user_id = '<uuid from 0e>' where user_id is null;
--   For push subscriptions with no owner, the simplest fix is to delete them;
--   the user then turns reminders on again on his phone:
--     delete from public.personal_task_push_subs where user_id is null;
--
-- If personal_task_push_subs has NO user_id column at all (0a), STEP 1
-- stops. Add it first, then backfill or delete the rows, then run STEP 1:
--     alter table public.personal_task_push_subs add column user_id uuid;

-- ---------------------------------------------------------------------
-- STEP 1 · ENABLE RLS WITH OWNER-ONLY POLICIES
-- ---------------------------------------------------------------------
begin;

do $$
declare
  t      text;
  v_type text;
  v_null bigint;
  v_orph bigint;
begin
  foreach t in array array['personal_tasks', 'personal_task_push_subs'] loop
    select data_type into v_type
    from information_schema.columns
    where table_schema = 'public' and table_name = t and column_name = 'user_id';
    if v_type is null then
      raise exception 'public.% has no user_id column. See the header: add it and backfill first.', t;
    end if;
    if v_type <> 'uuid' then
      raise exception 'public.%.user_id is % (expected uuid). Convert it before running this file.', t, v_type;
    end if;
    execute format('select count(*) from public.%I where user_id is null', t) into v_null;
    if v_null > 0 then
      raise exception 'public.% has % row(s) with user_id NULL. Under RLS they would disappear from the apps. Backfill them first (see the header), then run again. Nothing was changed.', t, v_null;
    end if;
    execute format('select count(*) from public.%I where user_id not in (select id from auth.users)', t) into v_orph;
    if v_orph > 0 then
      raise notice 'public.% has % row(s) whose user_id is not in auth.users; they will not be visible to anyone.', t, v_orph;
    end if;
  end loop;
end $$;

-- Remove every existing policy on the two tables. Policies are OR-ed, so
-- one leftover permissive policy (e.g. "authenticated using (true)")
-- would cancel the owner-only rules below. STEP 0b shows what is removed.
do $$
declare r record;
begin
  for r in
    select tablename, policyname from pg_policies
    where schemaname = 'public' and tablename in ('personal_tasks', 'personal_task_push_subs')
  loop
    raise notice 'dropping policy % on %', r.policyname, r.tablename;
    execute format('drop policy %I on public.%I', r.policyname, r.tablename);
  end loop;
end $$;

-- Owner column: filled automatically with the logged-in user, never NULL.
alter table public.personal_tasks          alter column user_id set default auth.uid();
alter table public.personal_tasks          alter column user_id set not null;
alter table public.personal_task_push_subs alter column user_id set default auth.uid();
alter table public.personal_task_push_subs alter column user_id set not null;

alter table public.personal_tasks          enable row level security;
alter table public.personal_task_push_subs enable row level security;

-- personal_tasks: each user only his own rows
create policy personal_tasks_select_own on public.personal_tasks
  for select to authenticated using (user_id = (select auth.uid()));
create policy personal_tasks_insert_own on public.personal_tasks
  for insert to authenticated with check (user_id = (select auth.uid()));
create policy personal_tasks_update_own on public.personal_tasks
  for update to authenticated using (user_id = (select auth.uid())) with check (user_id = (select auth.uid()));
create policy personal_tasks_delete_own on public.personal_tasks
  for delete to authenticated using (user_id = (select auth.uid()));

-- personal_task_push_subs: same rule (the app upserts by endpoint and
-- deletes by endpoint; user_id is filled by the default above)
create policy push_subs_select_own on public.personal_task_push_subs
  for select to authenticated using (user_id = (select auth.uid()));
create policy push_subs_insert_own on public.personal_task_push_subs
  for insert to authenticated with check (user_id = (select auth.uid()));
create policy push_subs_update_own on public.personal_task_push_subs
  for update to authenticated using (user_id = (select auth.uid())) with check (user_id = (select auth.uid()));
create policy push_subs_delete_own on public.personal_task_push_subs
  for delete to authenticated using (user_id = (select auth.uid()));

-- The public (anon) key gets nothing on these tables.
revoke all on table public.personal_tasks, public.personal_task_push_subs from anon;
grant select, insert, update, delete on table public.personal_tasks, public.personal_task_push_subs to authenticated;

commit;

notify pgrst, 'reload schema';

-- ---------------------------------------------------------------------
-- STEP 2 · VERIFY (read-only). Expect rowsecurity = true and exactly the
-- 8 policies created above.
-- ---------------------------------------------------------------------
--   select tablename, rowsecurity from pg_tables
--   where schemaname = 'public' and tablename in ('personal_tasks', 'personal_task_push_subs');
--   select tablename, policyname, cmd, roles, qual, with_check from pg_policies
--   where schemaname = 'public' and tablename in ('personal_tasks', 'personal_task_push_subs')
--   order by 1, 2;
--
-- ALSO (dashboard, not SQL): Authentication -> Sign In / Providers ->
-- turn OFF "Allow new users to sign up". In this project users are
-- created by an admin; taom-techni and the tasks apps only sign in.
--
-- ROLLBACK (only if something breaks and you need the old behaviour):
--   alter table public.personal_tasks disable row level security;
--   alter table public.personal_task_push_subs disable row level security;
