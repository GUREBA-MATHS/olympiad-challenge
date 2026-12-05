-- =====================================================================
-- Olympiad Challenge (Gureba) — database schema, access rules and functions
-- Run in Supabase: Dashboard → SQL Editor → New query → paste → Run.
-- Safe to re-run: it drops and recreates the app's functions and policies,
-- but CREATE TABLE IF NOT EXISTS keeps existing data.
--
-- Access is per subject (section): Mathematics, Physics, Chemistry, Biology,
-- Junior Science, Informatics. Every new account gets a short demo in every
-- subject; codes and subscriptions open one, several or all subjects.
-- Every answer is stored (LMS): progress by subject, topic and subtopic,
-- class reports for teachers, school reports, and assignments.
-- =====================================================================

create extension if not exists pgcrypto with schema extensions;

-- the app's functions are dropped first, so that a changed signature never leaves an old copy behind
do $$ declare r record; begin
  for r in select p.oid::regprocedure sig from pg_proc p join pg_namespace n on n.oid = p.pronamespace
           where n.nspname = 'public' and p.proname = any (array[
             'my_role','is_staff','setting_int','setting_bool','my_school_id','teaches_student','in_class','teaches_class',
             'subject_list','clean_subjects','subject_until','subs_of','full_subjects','full_until_of','access_of','assigned_qids',
             'can_see_question','report_subjects','answer_ok','random_token','code_hash','can_manage','handle_new_user',
             'list_schools','username_available','me','get_catalog','get_my_questions','get_figures','update_my_profile',
             'redeem_code','request_access','create_class','join_class','my_classes','delete_my_account',
             'user_stats','people_rows','admin_overview','admin_people','admin_set_role','admin_set_status','admin_set_subscription',
             'admin_make_codes','admin_codes','admin_revoke_codes','admin_requests_done','admin_schools','admin_school_set',
             'admin_settings_set','admin_rebuild_demo','reset_password','admin_delete_users','school_people','school_set_members',
             'teacher_classes','class_people','qstate','progress_json','my_progress','student_progress','my_answer_state',
             'record_answers','submit_exam','make_recovery_code','reset_password_with_code','request_password_reset','admin_pw_requests_done','can_reset','pw_requests_for_me','pw_requests_log','give_temp_password','set_my_password','password_guess','record_password_change','class_report','class_questions','class_assignments_json','create_assignment',
             'delete_assignment','assignment_report','my_assignments','school_report'])
  loop execute 'drop function if exists ' || r.sig || ' cascade'; end loop;
end $$;

-- ---------------------------------------------------------------------
-- Tables
-- ---------------------------------------------------------------------
create table if not exists public.settings (
  key   text primary key,
  value jsonb not null
);

create table if not exists public.schools (
  id           uuid primary key default gen_random_uuid(),
  name         text not null,
  state        text,
  city         text,
  contact_name text,
  contact      text,
  status       text not null default 'pending' check (status in ('pending', 'approved', 'rejected')),
  seats        int not null default 0,
  created_at   timestamptz not null default now(),
  decided_at   timestamptz,
  decided_by   uuid
);

create table if not exists public.profiles (
  id            uuid primary key references auth.users (id) on delete cascade,
  username      text not null unique check (username ~ '^[a-z0-9_.]{3,20}$'),
  ref           text not null unique,                       -- account number shown to the user, e.g. OC-7K3M9
  display_name  text not null,
  role          text not null default 'student' check (role in ('owner', 'admin', 'school_admin', 'teacher', 'student')),
  status        text not null default 'active' check (status in ('active', 'blocked')),
  level         text,
  class_name    text,
  subjects      text[] not null default '{}',               -- the sections the person joined (teachers: the subjects they teach)
  phone         text,
  school_id     uuid references public.schools (id) on delete set null,
  school_status text not null default 'none' check (school_status in ('none', 'pending', 'approved', 'rejected')),
  seat          boolean not null default false,
  demo_until    timestamptz not null default (now() + interval '3 days'),
  created_at    timestamptz not null default now(),
  last_seen     timestamptz,
  must_change_pw boolean not null default false,          -- signed in with a temporary password: must choose a new one
  temp_pw_until  timestamptz                               -- the temporary password works until then
);
alter table public.profiles add column if not exists must_change_pw boolean not null default false;
alter table public.profiles add column if not exists temp_pw_until timestamptz;
create index if not exists profiles_school on public.profiles (school_id);

-- paid access, one row per person and subject (stacks: a new code adds days on top of the time left)
create table if not exists public.subscriptions (
  user_id    uuid not null references public.profiles (id) on delete cascade,
  subject    text not null,
  until      timestamptz not null,
  updated_at timestamptz not null default now(),
  primary key (user_id, subject)
);

-- a school's licence, per subject; seat holders share it
create table if not exists public.school_subs (
  school_id uuid not null references public.schools (id) on delete cascade,
  subject   text not null,
  until     timestamptz not null,
  primary key (school_id, subject)
);

create table if not exists public.classes (
  id         uuid primary key default gen_random_uuid(),
  teacher_id uuid not null references public.profiles (id) on delete cascade,
  name       text not null,
  join_code  text not null unique,
  created_at timestamptz not null default now()
);

create table if not exists public.class_members (
  class_id   uuid not null references public.classes (id) on delete cascade,
  student_id uuid not null references public.profiles (id) on delete cascade,
  joined_at  timestamptz not null default now(),
  primary key (class_id, student_id)
);

create table if not exists public.papers (
  id   text primary key,
  ord  int not null,
  data jsonb not null
);

create table if not exists public.questions (
  id       text primary key,
  ord      int not null,
  subject  text not null,
  topic    text,
  is_demo  boolean not null default false,
  meta     jsonb not null,           -- tags only (no question text)
  body     jsonb not null,           -- question, options, answer, notes, figure key
  sol      jsonb                     -- worked solution
);
create index if not exists questions_demo on public.questions (is_demo);
create index if not exists questions_subject on public.questions (subject, topic);

create table if not exists public.figures (
  key  text primary key,
  qid  text,
  data jsonb not null
);

create table if not exists public.access_codes (
  id         uuid primary key default gen_random_uuid(),
  code_hash  text not null unique,
  code_plain text,                   -- kept only for codes made for one named user (shown on that user's screen)
  hint       text not null,
  plan       text not null check (plan in ('student', 'teacher', 'school', 'any')),
  subjects   text[],                 -- null = every subject
  days       int not null check (days > 0),
  seats      int not null default 0,
  max_uses   int not null default 1 check (max_uses > 0),
  uses       int not null default 0,
  for_user   uuid references public.profiles (id) on delete cascade,
  expires_at timestamptz,
  revoked    boolean not null default false,
  note       text,
  created_by uuid,
  created_at timestamptz not null default now()
);

create table if not exists public.redemptions (
  id          bigserial primary key,
  code_id     uuid references public.access_codes (id) on delete set null,
  user_id     uuid references public.profiles (id) on delete set null,
  school_id   uuid references public.schools (id) on delete set null,
  at          timestamptz not null default now(),
  valid_until timestamptz
);

create table if not exists public.subscription_log (
  id         bigserial primary key,
  user_id    uuid references public.profiles (id) on delete cascade,
  school_id  uuid references public.schools (id) on delete cascade,
  subject    text,
  source     text not null,          -- code / manual / demo
  old_until  timestamptz,
  new_until  timestamptz,
  by_user    uuid,
  note       text,
  at         timestamptz not null default now()
);

create table if not exists public.access_requests (
  id         bigserial primary key,
  user_id    uuid not null references public.profiles (id) on delete cascade,
  subjects   text[],                 -- the sections asked for (null = not said)
  contact    text,
  note       text,
  status     text not null default 'open' check (status in ('open', 'done', 'rejected')),
  created_at timestamptz not null default now(),
  handled_by uuid,
  handled_at timestamptz
);

create table if not exists public.code_attempts (
  id      bigserial primary key,
  user_id uuid not null,
  at      timestamptz not null default now(),
  ok      boolean not null
);

-- password recovery: one code per person (only its hash is kept), requests to the owner or school, and tries
create table if not exists public.recovery_codes (
  user_id    uuid primary key references public.profiles (id) on delete cascade,
  code_hash  text not null,
  created_at timestamptz not null default now()
);

create table if not exists public.password_requests (
  id         bigserial primary key,
  user_id    uuid not null references public.profiles (id) on delete cascade,
  contact    text,
  note       text,
  status     text not null default 'open' check (status in ('open', 'done', 'rejected')),
  created_at timestamptz not null default now(),
  handled_by uuid,
  handled_at timestamptz
);

alter table public.password_requests add column if not exists guess_match text;   -- current / earlier / none / empty: the remembered password itself is never kept

-- earlier passwords (hashes only), to check a "password I remember" without showing it to anyone
create table if not exists public.password_history (
  id      bigserial primary key,
  user_id uuid not null references public.profiles (id) on delete cascade,
  hash    text not null,
  at      timestamptz not null default now()
);
create index if not exists password_history_user on public.password_history (user_id, at);

create table if not exists public.recovery_attempts (
  id       bigserial primary key,
  username text not null,
  at       timestamptz not null default now(),
  ok       boolean not null
);

create table if not exists public.events (
  id        bigserial primary key,
  user_id   uuid not null references public.profiles (id) on delete cascade,
  at        timestamptz not null default now(),
  client_at timestamptz,
  session   text,
  type      text not null check (type in ('register', 'login', 'logout', 'heartbeat', 'view_question', 'answer', 'start_exam', 'finish_exam', 'code_redeemed', 'page')),
  qid       text,
  data      jsonb
);
create index if not exists events_user_at on public.events (user_id, at);
create index if not exists events_type_at on public.events (type, at);

-- LMS: homework set by a teacher for one class
create table if not exists public.assignments (
  id         uuid primary key default gen_random_uuid(),
  class_id   uuid not null references public.classes (id) on delete cascade,
  teacher_id uuid not null references public.profiles (id) on delete cascade,
  title      text not null,
  subject    text,                   -- one subject, or 'Mixed'
  qids       text[] not null,
  due_at     timestamptz,
  time_limit int,                    -- minutes for the whole assignment; null = no limit
  created_at timestamptz not null default now()
);
create index if not exists assignments_class on public.assignments (class_id);

create table if not exists public.submissions (
  assignment_id uuid not null references public.assignments (id) on delete cascade,
  student_id    uuid not null references public.profiles (id) on delete cascade,
  submitted_at  timestamptz not null default now(),
  total         int not null,
  answered      int not null,
  correct       int not null,
  secs          int,
  answers       jsonb,               -- {question id: chosen letter}
  primary key (assignment_id, student_id)
);

-- LMS: every answer (practice, exam or assignment). Written only through record_answers / submit_exam.
create table if not exists public.attempts (
  id        bigserial primary key,
  user_id   uuid not null references public.profiles (id) on delete cascade,
  cid       text,                    -- id made by the browser, so that a resent answer is stored once
  qid       text not null,
  subject   text not null,
  choice    text,                    -- chosen letter (multiple choice); null when self-marked
  ok        boolean not null,
  secs      int,
  mode      text not null default 'practice' check (mode in ('practice', 'exam', 'assignment')),
  ref       text,                    -- exam session or assignment id
  at        timestamptz not null default now(),
  client_at timestamptz,
  unique (user_id, cid)
);
create index if not exists attempts_user_q on public.attempts (user_id, qid, at);
create index if not exists attempts_q on public.attempts (qid);
create index if not exists attempts_at on public.attempts (at);

create table if not exists public.exams (
  id            bigserial primary key,
  user_id       uuid not null references public.profiles (id) on delete cascade,
  at            timestamptz not null default now(),
  n             int not null,
  answered      int not null,
  correct       int not null,
  secs          int,
  descr         text,
  subject       text,
  qids          text[],
  assignment_id uuid references public.assignments (id) on delete set null
);
create index if not exists exams_user on public.exams (user_id, at);

insert into public.settings (key, value) values
  ('demo_days', '3'),
  ('demo_topics_per_subject', '3'),
  ('demo_questions_per_subject', '15'),
  ('assignment_open_access', 'true'),
  ('temp_password_minutes', '10')
on conflict (key) do nothing;

-- ---------------------------------------------------------------------
-- Helpers
-- ---------------------------------------------------------------------
create or replace function public.my_role() returns text
language sql stable security definer set search_path = public as $$
  select role from public.profiles where id = auth.uid() and status = 'active'
$$;

create or replace function public.is_staff() returns boolean
language sql stable security definer set search_path = public as $$
  select coalesce(public.my_role() in ('owner', 'admin'), false)
$$;

create or replace function public.setting_int(k text, dflt int) returns int
language sql stable security definer set search_path = public as $$
  select coalesce((select (value #>> '{}')::int from public.settings where key = k), dflt)
$$;

create or replace function public.setting_bool(k text, dflt boolean) returns boolean
language sql stable security definer set search_path = public as $$
  select coalesce((select (value #>> '{}')::boolean from public.settings where key = k), dflt)
$$;

create or replace function public.my_school_id() returns uuid
language sql stable security definer set search_path = public as $$
  select school_id from public.profiles where id = auth.uid()
$$;

create or replace function public.teaches_student(uid uuid) returns boolean
language sql stable security definer set search_path = public as $$
  select exists (select 1 from public.class_members cm join public.classes c on c.id = cm.class_id
                 where cm.student_id = uid and c.teacher_id = auth.uid())
$$;

create or replace function public.in_class(cid uuid) returns boolean
language sql stable security definer set search_path = public as $$
  select exists (select 1 from public.class_members where class_id = cid and student_id = auth.uid())
$$;

create or replace function public.teaches_class(cid uuid) returns boolean
language sql stable security definer set search_path = public as $$
  select exists (select 1 from public.classes where id = cid and teacher_id = auth.uid())
$$;

-- the subjects of the question bank, in a fixed order (before the import: the six standard sections)
create or replace function public.subject_list() returns text[]
language sql stable security definer set search_path = public as $$
  select coalesce(
    (select array_agg(subject order by coalesce(array_position(array['Mathematics', 'Junior Science', 'Physics', 'Chemistry', 'Biology', 'Informatics']::text[], subject), 99), subject)
       from (select distinct subject from public.questions) s),
    array['Mathematics', 'Junior Science', 'Physics', 'Chemistry', 'Biology', 'Informatics']::text[])
$$;

-- keep only known subjects, in the standard order
create or replace function public.clean_subjects(s text[]) returns text[]
language sql stable security definer set search_path = public as $$
  select coalesce(array_agg(x order by o), '{}') from unnest(public.subject_list()) with ordinality t(x, o) where x = any (coalesce(s, '{}'))
$$;

-- end of paid access to one subject: personal subscription or a school seat, whichever is later
create or replace function public.subject_until(uid uuid, subj text) returns timestamptz
language sql stable security definer set search_path = public as $$
  select case when p.role in ('owner', 'admin') then 'infinity'::timestamptz else nullif(greatest(
      coalesce((select u.until from public.subscriptions u where u.user_id = p.id and u.subject = subj), '-infinity'),
      case when p.school_id is not null and p.school_status = 'approved' and p.seat and s.status = 'approved'
           then coalesce((select x.until from public.school_subs x where x.school_id = p.school_id and x.subject = subj), '-infinity')
           else '-infinity' end), '-infinity'::timestamptz) end
  from public.profiles p left join public.schools s on s.id = p.school_id where p.id = uid
$$;

-- {subject: end of paid access} for every subject the person ever had
create or replace function public.subs_of(uid uuid) returns jsonb
language sql stable security definer set search_path = public as $$
  select coalesce(jsonb_object_agg(sj, u), '{}'::jsonb)
  from (select sj, public.subject_until(uid, sj) u from unnest(public.subject_list()) sj) x where u is not null
$$;

-- subjects with paid access now
create or replace function public.full_subjects(uid uuid) returns text[]
language sql stable security definer set search_path = public as $$
  select coalesce(array_agg(sj order by o), '{}') from unnest(public.subject_list()) with ordinality t(sj, o)
  where exists (select 1 from public.profiles where id = uid and status = 'active') and public.subject_until(uid, sj) > now()
$$;

create or replace function public.full_until_of(uid uuid) returns timestamptz
language sql stable security definer set search_path = public as $$
  select max(public.subject_until(uid, sj)) from unnest(public.subject_list()) sj
$$;

-- 'full' (at least one subject paid) | 'demo' | 'expired' | 'blocked'
create or replace function public.access_of(uid uuid) returns text
language sql stable security definer set search_path = public as $$
  select case
    when p.status <> 'active' then 'blocked'
    when cardinality(public.full_subjects(uid)) > 0 then 'full'
    when p.demo_until > now() then 'demo'
    else 'expired'
  end
  from public.profiles p where p.id = uid
$$;

-- questions in assignments of the person's classes (open to them while the setting is on)
create or replace function public.assigned_qids(uid uuid) returns text[]
language sql stable security definer set search_path = public as $$
  select coalesce(array_agg(distinct x), '{}') from public.assignments a
  join public.class_members m on m.class_id = a.class_id and m.student_id = uid
  cross join lateral unnest(a.qids) x
  where public.setting_bool('assignment_open_access', true)
$$;

create or replace function public.can_see_question(uid uuid, qid text) returns boolean
language sql stable security definer set search_path = public as $$
  select coalesce((select p.status = 'active' and (q.subject = any (public.full_subjects(uid)) or (p.demo_until > now() and q.is_demo) or q.id = any (public.assigned_qids(uid)))
                   from public.profiles p, public.questions q where p.id = uid and q.id = qid), false)
$$;

-- subjects whose answers a viewer may see in reports: teachers only the subjects they teach (and can open)
create or replace function public.report_subjects(viewer uuid) returns text[]
language sql stable security definer set search_path = public as $$
  select case when p.role in ('owner', 'admin', 'school_admin', 'student') then public.subject_list()
    else coalesce((select array_agg(sj order by o) from unnest(public.subject_list()) with ordinality t(sj, o)
                   where sj = any (p.subjects) and (p.demo_until > now() or sj = any (public.full_subjects(p.id)))), '{}') end
  from public.profiles p where p.id = viewer and p.status = 'active'
$$;

-- multiple choice: the server checks the letter; other questions: the student's own mark
create or replace function public.answer_ok(q public.questions, choice text, claimed boolean) returns boolean
language sql immutable as $$
  select case when jsonb_typeof(q.body -> 'o') = 'array' and jsonb_array_length(q.body -> 'o') > 0 and coalesce(q.body ->> 'a', '') ~ '^[A-Ea-e]$'
    then upper(coalesce(choice, '')) = upper(q.body ->> 'a') else coalesce(claimed, false) end
$$;

-- random letters and digits from a secure random source (no 0/O, 1/I/L)
create or replace function public.random_token(n int) returns text
language sql volatile set search_path = public as $$
  select string_agg(substr('ABCDEFGHJKMNPQRSTUVWXYZ23456789', 1 + (get_byte(x.b, i) % 31), 1), '' order by i)
  from (select extensions.gen_random_bytes(n) b) x, generate_series(0, n - 1) i
$$;

create or replace function public.code_hash(c text) returns text
language sql immutable set search_path = public as $$
  select encode(extensions.digest(upper(regexp_replace(coalesce(c, ''), '[^A-Za-z0-9]', '', 'g')), 'sha256'), 'hex')
$$;

-- who may manage whom: owner > admin > everyone else; school admins only their own school's students/teachers
create or replace function public.can_manage(target uuid) returns boolean
language plpgsql stable security definer set search_path = public as $$
declare me public.profiles; t public.profiles;
begin
  select * into me from public.profiles where id = auth.uid() and status = 'active';
  select * into t from public.profiles where id = target;
  if me.id is null or t.id is null or me.id = t.id then return false; end if;
  if me.role = 'owner' then return t.role <> 'owner'; end if;
  if me.role = 'admin' then return t.role in ('school_admin', 'teacher', 'student'); end if;
  if me.role = 'school_admin' then return t.school_id = me.school_id and t.role in ('teacher', 'student'); end if;
  return false;
end $$;

-- ---------------------------------------------------------------------
-- New user → profile (and a pending school for school accounts)
-- ---------------------------------------------------------------------
create or replace function public.handle_new_user() returns trigger
language plpgsql security definer set search_path = public as $$
declare
  m jsonb := coalesce(new.raw_user_meta_data, '{}'::jsonb);
  r text := coalesce(m ->> 'role', 'student');
  subj text[] := case when jsonb_typeof(m -> 'subjects') = 'array' then array(select jsonb_array_elements_text(m -> 'subjects'))
                      else string_to_array(coalesce(m ->> 'subjects', ''), ',') end;
  sid uuid; v_ref text; tries int := 0;
begin
  if r not in ('student', 'teacher', 'school_admin') then r := 'student'; end if;
  loop
    v_ref := 'OC-' || public.random_token(5);
    exit when not exists (select 1 from public.profiles p where p.ref = v_ref);
    tries := tries + 1; if tries > 20 then raise exception 'could not make an account number'; end if;
  end loop;
  if r = 'school_admin' then
    insert into public.schools (name, state, city, contact_name, contact)
    values (coalesce(nullif(trim(m ->> 'school_name'), ''), 'New school'), m ->> 'state', m ->> 'city', m ->> 'contact_name', m ->> 'contact')
    returning id into sid;
  elsif nullif(m ->> 'school_id', '') is not null then
    select id into sid from public.schools where id = (m ->> 'school_id')::uuid and status = 'approved';
  end if;
  insert into public.profiles (id, username, ref, display_name, role, level, class_name, subjects, phone, school_id, school_status, seat, demo_until)
  values (new.id, lower(m ->> 'username'), v_ref, coalesce(nullif(trim(m ->> 'display_name'), ''), m ->> 'username'), r,
          m ->> 'level', m ->> 'class_name', public.clean_subjects(array(select trim(x) from unnest(subj) x)), m ->> 'phone', sid,
          case when sid is null then 'none' when r = 'school_admin' then 'approved' else 'pending' end,
          r = 'school_admin',
          now() + make_interval(days => public.setting_int('demo_days', 3)));
  insert into public.events (user_id, type, data) values (new.id, 'register', jsonb_build_object('role', r));
  return new;
end $$;

create or replace function public.record_password_change() returns trigger
language plpgsql security definer set search_path = public as $$
begin
  if old.encrypted_password is not null and new.encrypted_password is distinct from old.encrypted_password
     and exists (select 1 from public.profiles where id = new.id) then
    insert into public.password_history (user_id, hash) values (new.id, old.encrypted_password);
    delete from public.password_history where user_id = new.id and id not in (select id from public.password_history where user_id = new.id order by at desc, id desc limit 5);
  end if;
  return new;
end $$;

drop trigger if exists on_auth_user_password on auth.users;
create trigger on_auth_user_password after update of encrypted_password on auth.users
  for each row execute function public.record_password_change();

drop trigger if exists on_auth_user_created on auth.users;
create trigger on_auth_user_created after insert on auth.users
  for each row execute function public.handle_new_user();

-- ---------------------------------------------------------------------
-- Row level security
-- ---------------------------------------------------------------------
alter table public.settings         enable row level security;
alter table public.schools          enable row level security;
alter table public.profiles         enable row level security;
alter table public.subscriptions    enable row level security;
alter table public.school_subs      enable row level security;
alter table public.classes          enable row level security;
alter table public.class_members    enable row level security;
alter table public.papers           enable row level security;
alter table public.questions        enable row level security;
alter table public.figures          enable row level security;
alter table public.access_codes     enable row level security;
alter table public.redemptions      enable row level security;
alter table public.subscription_log enable row level security;
alter table public.access_requests  enable row level security;
alter table public.code_attempts    enable row level security;
alter table public.recovery_codes   enable row level security;
alter table public.password_requests enable row level security;
alter table public.recovery_attempts enable row level security;
alter table public.password_history enable row level security;
alter table public.events           enable row level security;
alter table public.assignments      enable row level security;
alter table public.submissions      enable row level security;
alter table public.attempts         enable row level security;
alter table public.exams            enable row level security;

do $$ declare r record; begin
  for r in select policyname, tablename from pg_policies where schemaname = 'public' loop
    execute format('drop policy if exists %I on public.%I', r.policyname, r.tablename);
  end loop;
end $$;

create policy settings_read  on public.settings for select to authenticated using (true);
create policy settings_staff on public.settings for all    to authenticated using (public.is_staff()) with check (public.is_staff());

create policy schools_read  on public.schools for select to authenticated
  using (public.is_staff() or id = public.my_school_id());
create policy schools_staff on public.schools for all to authenticated using (public.is_staff()) with check (public.is_staff());

create policy profiles_read on public.profiles for select to authenticated using (
  id = auth.uid() or public.is_staff()
  or (public.my_role() = 'school_admin' and school_id = public.my_school_id())
  or public.teaches_student(id));

create policy subs_read        on public.subscriptions for select to authenticated using (user_id = auth.uid() or public.is_staff());
create policy school_subs_read on public.school_subs   for select to authenticated using (public.is_staff() or school_id = public.my_school_id());

create policy classes_read on public.classes for select to authenticated using (
  teacher_id = auth.uid() or public.is_staff() or public.in_class(id));
create policy classes_teacher on public.classes for all to authenticated
  using (teacher_id = auth.uid()) with check (teacher_id = auth.uid() and public.my_role() in ('teacher', 'school_admin', 'admin', 'owner'));

create policy members_read on public.class_members for select to authenticated using (
  student_id = auth.uid() or public.is_staff() or public.teaches_class(class_id));
create policy members_teacher_delete on public.class_members for delete to authenticated using (
  student_id = auth.uid() or public.teaches_class(class_id));

create policy papers_read  on public.papers    for select to authenticated using (true);
create policy papers_staff on public.papers    for all    to authenticated using (public.is_staff()) with check (public.is_staff());
create policy questions_staff on public.questions for all to authenticated using (public.is_staff()) with check (public.is_staff());
create policy figures_staff   on public.figures   for all to authenticated using (public.is_staff()) with check (public.is_staff());

create policy codes_staff on public.access_codes     for select to authenticated using (public.is_staff());
create policy red_staff   on public.redemptions      for select to authenticated using (public.is_staff() or user_id = auth.uid());
create policy log_staff   on public.subscription_log for select to authenticated using (public.is_staff() or user_id = auth.uid());

create policy req_own   on public.access_requests for select to authenticated using (user_id = auth.uid() or public.is_staff());
create policy req_staff on public.access_requests for update to authenticated using (public.is_staff()) with check (public.is_staff());
create policy pwreq_staff on public.password_requests for select to authenticated using (public.is_staff() or user_id = auth.uid());

create policy events_insert on public.events for insert to authenticated
  with check (user_id = auth.uid() and type in ('login', 'logout', 'heartbeat', 'view_question', 'start_exam', 'finish_exam', 'page'));
create policy events_read on public.events for select to authenticated using (user_id = auth.uid() or public.is_staff());

create policy assignments_read on public.assignments for select to authenticated using (
  teacher_id = auth.uid() or public.is_staff() or public.in_class(class_id));
create policy submissions_read on public.submissions for select to authenticated using (
  student_id = auth.uid() or public.is_staff() or exists (select 1 from public.assignments a where a.id = assignment_id and a.teacher_id = auth.uid()));
create policy attempts_read on public.attempts for select to authenticated using (user_id = auth.uid() or public.is_staff());
create policy exams_read    on public.exams    for select to authenticated using (user_id = auth.uid() or public.is_staff());

grant usage on schema public to anon, authenticated;
grant select, insert, update, delete on all tables in schema public to authenticated;
grant usage, select on all sequences in schema public to authenticated;
revoke all on all tables in schema public from anon;

-- ---------------------------------------------------------------------
-- Functions for everyone (sign-up form)
-- ---------------------------------------------------------------------
create or replace function public.list_schools() returns table (id uuid, name text, city text, state text)
language sql stable security definer set search_path = public as $$
  select id, name, city, state from public.schools where status = 'approved' order by name
$$;

create or replace function public.username_available(u text) returns boolean
language sql stable security definer set search_path = public as $$
  select lower(u) ~ '^[a-z0-9_.]{3,20}$' and not exists (select 1 from public.profiles where username = lower(u))
$$;

-- ---------------------------------------------------------------------
-- Functions for signed-in users
-- ---------------------------------------------------------------------
create or replace function public.me() returns jsonb
language plpgsql volatile security definer set search_path = public as $$
declare p public.profiles; s public.schools; acc text;
begin
  select * into p from public.profiles where id = auth.uid();
  if p.id is null then return null; end if;
  update public.profiles set last_seen = now() where id = p.id;
  if p.school_id is not null then select * into s from public.schools where id = p.school_id; end if;
  acc := public.access_of(p.id);
  return jsonb_build_object(
    'id', p.id, 'username', p.username, 'ref', p.ref, 'display_name', p.display_name, 'role', p.role, 'status', p.status,
    'level', p.level, 'class_name', p.class_name, 'subjects', to_jsonb(p.subjects), 'phone', p.phone,
    'school', case when s.id is null then null else jsonb_build_object('id', s.id, 'name', s.name, 'status', s.status, 'seats', s.seats,
                 'subs', coalesce((select jsonb_object_agg(x.subject, x.until) from public.school_subs x where x.school_id = s.id), '{}'::jsonb),
                 'used_seats', (select count(*) from public.profiles x where x.school_id = s.id and x.seat and x.role in ('student', 'teacher'))) end,
    'school_status', p.school_status, 'seat', p.seat,
    'access', acc, 'demo_until', p.demo_until, 'full_until', public.full_until_of(p.id),
    'full_subjects', to_jsonb(public.full_subjects(p.id)),
    'teach_subjects', to_jsonb(coalesce(public.report_subjects(p.id), '{}')),
    'sections', (select coalesce(jsonb_agg(jsonb_build_object('subject', sj,
                   'total', (select count(*) from public.questions q where q.subject = sj),
                   'demo', (select count(*) from public.questions q where q.subject = sj and q.is_demo),
                   'until', public.subject_until(p.id, sj),
                   'full', coalesce(public.subject_until(p.id, sj) > now(), false),
                   'mine', sj = any (p.subjects)) order by o), '[]'::jsonb)
                 from unnest(public.subject_list()) with ordinality t(sj, o)),
    'created_at', p.created_at,
    'codes', coalesce((select jsonb_agg(jsonb_build_object('id', c.id, 'code', c.code_plain, 'days', c.days, 'subjects', to_jsonb(c.subjects), 'note', c.note, 'created_at', c.created_at) order by c.created_at)
                       from public.access_codes c where c.for_user = p.id and not c.revoked and c.uses < c.max_uses
                       and (c.expires_at is null or c.expires_at > now())), '[]'::jsonb),
    'open_request', (select jsonb_build_object('subjects', to_jsonb(r.subjects), 'contact', r.contact, 'note', r.note, 'at', r.created_at)
                     from public.access_requests r where r.user_id = p.id and r.status = 'open' order by r.created_at desc limit 1),
    'has_recovery', exists (select 1 from public.recovery_codes r where r.user_id = p.id),
    'must_change_pw', p.must_change_pw,
    'temp_expired', p.must_change_pw and coalesce(p.temp_pw_until < now(), false),
    'pw_requests', case when p.role in ('owner', 'admin', 'school_admin', 'teacher') then
                     (select count(*) from public.password_requests w where w.status = 'open' and public.can_reset(w.user_id)) else 0 end,
    'recovery_at', (select r.created_at from public.recovery_codes r where r.user_id = p.id),
    'open_assignments', (select count(*) from public.assignments a join public.class_members m on m.class_id = a.class_id and m.student_id = p.id
                         where not exists (select 1 from public.submissions x where x.assignment_id = a.id and x.student_id = p.id)),
    'demo_count', (select count(*) from public.questions where is_demo),
    'total_count', (select count(*) from public.questions));
end $$;

-- tags of every question (no text): lets demo users see what the full archive contains
create or replace function public.get_catalog() returns jsonb
language sql stable security definer set search_path = public as $$
  select case when public.access_of(auth.uid()) in ('full', 'demo') then jsonb_build_object(
    'papers', coalesce((select jsonb_agg(data order by ord) from public.papers), '[]'::jsonb),
    'meta',   coalesce((select jsonb_agg(meta || jsonb_build_object('demo', is_demo) order by ord) from public.questions), '[]'::jsonb))
  else null end
$$;

-- every question the caller may see, as one array (tags + text + answer + solution); one value, so no row limit applies
create or replace function public.get_my_questions() returns jsonb
language plpgsql stable security definer set search_path = public as $$
declare uid uuid := auth.uid(); act boolean; demo boolean; fs text[]; asg text[];
begin
  select status = 'active', demo_until > now() into act, demo from public.profiles where id = uid;
  if not coalesce(act, false) then return '[]'::jsonb; end if;
  fs := public.full_subjects(uid); asg := public.assigned_qids(uid);
  return (select coalesce(jsonb_agg(q.meta || q.body || jsonb_build_object('sol', q.sol, 'demo', q.is_demo, 'paid', q.subject = any (fs)) order by q.ord), '[]'::jsonb)
          from public.questions q where q.subject = any (fs) or (demo and q.is_demo) or q.id = any (asg));
end $$;

-- diagrams for questions the caller may see: {key: {src, w, h}}
create or replace function public.get_figures(keys text[]) returns jsonb
language sql stable security definer set search_path = public as $$
  select coalesce(jsonb_object_agg(f.key, f.data), '{}'::jsonb) from public.figures f
  where f.key = any (keys)
    and exists (select 1 from public.questions q where q.body ->> 'f' = f.key and public.can_see_question(auth.uid(), q.id))
$$;

create or replace function public.update_my_profile(p_display_name text, p_level text, p_class_name text, p_subjects text[], p_phone text, p_school_id uuid)
returns void language plpgsql security definer set search_path = public as $$
declare p public.profiles;
begin
  select * into p from public.profiles where id = auth.uid() and status = 'active';
  if p.id is null then raise exception 'Not signed in'; end if;
  update public.profiles set
    display_name = coalesce(nullif(trim(p_display_name), ''), display_name),
    level = p_level, class_name = p_class_name, subjects = case when p_subjects is null then subjects else public.clean_subjects(p_subjects) end, phone = p_phone
  where id = p.id;
  if p.role in ('student', 'teacher') and p_school_id is distinct from p.school_id then
    update public.profiles set school_id = (select id from public.schools where id = p_school_id and status = 'approved'),
      school_status = case when p_school_id is null then 'none' else 'pending' end, seat = false
    where id = p.id;
  end if;
end $$;

create or replace function public.redeem_code(p_code text) returns jsonb
language plpgsql security definer set search_path = public as $$
declare p public.profiles; c public.access_codes; subj text[]; sj text; o timestamptz; nw timestamptz; best timestamptz; fails int;
begin
  select * into p from public.profiles where id = auth.uid() and status = 'active';
  if p.id is null then raise exception 'Not signed in'; end if;
  select count(*) into fails from public.code_attempts where user_id = p.id and not ok and at > now() - interval '1 hour';
  if fails >= 8 then raise exception 'Too many wrong codes. Please try again in an hour.'; end if;
  select * into c from public.access_codes where code_hash = public.code_hash(p_code) for update;
  if c.id is null or c.revoked or c.uses >= c.max_uses or (c.expires_at is not null and c.expires_at < now())
     or (c.for_user is not null and c.for_user <> p.id) then
    insert into public.code_attempts (user_id, ok) values (p.id, false);
    return jsonb_build_object('error', 'This code is not valid or has already been used.');
  end if;
  subj := coalesce(nullif(public.clean_subjects(c.subjects), '{}'), public.subject_list());
  if c.plan = 'school' then
    if p.role <> 'school_admin' or p.school_id is null then raise exception 'School codes are entered by the school''s admin account.'; end if;
    foreach sj in array subj loop
      select until into o from public.school_subs where school_id = p.school_id and subject = sj;
      nw := greatest(coalesce(o, now()), now()) + make_interval(days => c.days);
      insert into public.school_subs (school_id, subject, until) values (p.school_id, sj, nw)
        on conflict (school_id, subject) do update set until = excluded.until;
      insert into public.subscription_log (school_id, subject, source, old_until, new_until, by_user, note) values (p.school_id, sj, 'code', o, nw, p.id, c.hint);
      best := greatest(best, nw);
    end loop;
    update public.schools set seats = greatest(seats, c.seats) where id = p.school_id;
  else
    if c.plan = 'student' and p.role <> 'student' then raise exception 'This is a student code.'; end if;
    if c.plan = 'teacher' and p.role not in ('teacher', 'school_admin') then raise exception 'This is a teacher code.'; end if;
    foreach sj in array subj loop
      select until into o from public.subscriptions where user_id = p.id and subject = sj;
      nw := greatest(coalesce(o, now()), now()) + make_interval(days => c.days);
      insert into public.subscriptions (user_id, subject, until) values (p.id, sj, nw)
        on conflict (user_id, subject) do update set until = excluded.until, updated_at = now();
      insert into public.subscription_log (user_id, subject, source, old_until, new_until, by_user, note) values (p.id, sj, 'code', o, nw, p.id, c.hint);
      best := greatest(best, nw);
    end loop;
    if p.role = 'student' and cardinality(subj) < cardinality(public.subject_list()) then
      update public.profiles set subjects = public.clean_subjects(subjects || subj) where id = p.id;
    end if;
  end if;
  update public.access_codes set uses = uses + 1 where id = c.id;
  insert into public.redemptions (code_id, user_id, school_id, valid_until) values (c.id, p.id, case when c.plan = 'school' then p.school_id end, best);
  insert into public.code_attempts (user_id, ok) values (p.id, true);
  insert into public.events (user_id, type, data) values (p.id, 'code_redeemed', jsonb_build_object('plan', c.plan, 'days', c.days, 'subjects', to_jsonb(subj)));
  update public.access_requests set status = 'done', handled_at = now() where user_id = p.id and status = 'open';
  return jsonb_build_object('plan', c.plan, 'days', c.days, 'subjects', to_jsonb(subj), 'until', best);
end $$;

create or replace function public.request_access(p_contact text, p_note text, p_subjects text[] default null) returns void
language plpgsql security definer set search_path = public as $$
declare subj text[] := nullif(public.clean_subjects(p_subjects), '{}');
begin
  if auth.uid() is null then raise exception 'Not signed in'; end if;
  if exists (select 1 from public.access_requests where user_id = auth.uid() and status = 'open') then
    update public.access_requests set contact = p_contact, note = p_note, subjects = subj, created_at = now() where user_id = auth.uid() and status = 'open';
  else
    insert into public.access_requests (user_id, contact, note, subjects) values (auth.uid(), p_contact, p_note, subj);
  end if;
end $$;

create or replace function public.create_class(p_name text) returns jsonb
language plpgsql security definer set search_path = public as $$
declare c public.classes; jc text;
begin
  if public.my_role() not in ('teacher', 'school_admin', 'admin', 'owner') then raise exception 'Only teachers can create classes.'; end if;
  loop jc := public.random_token(6); exit when not exists (select 1 from public.classes where join_code = jc); end loop;
  insert into public.classes (teacher_id, name, join_code) values (auth.uid(), coalesce(nullif(trim(p_name), ''), 'My class'), jc) returning * into c;
  return to_jsonb(c);
end $$;

create or replace function public.join_class(p_code text) returns jsonb
language plpgsql security definer set search_path = public as $$
declare c public.classes;
begin
  if public.my_role() is null then raise exception 'Not signed in'; end if;
  select * into c from public.classes where join_code = upper(trim(p_code));
  if c.id is null then raise exception 'No class has this code.'; end if;
  insert into public.class_members (class_id, student_id) values (c.id, auth.uid()) on conflict do nothing;
  return jsonb_build_object('class', c.name, 'teacher', (select display_name from public.profiles where id = c.teacher_id));
end $$;

create or replace function public.my_classes() returns jsonb
language sql stable security definer set search_path = public as $$
  select coalesce(jsonb_agg(jsonb_build_object('id', c.id, 'name', c.name, 'teacher', t.display_name)), '[]'::jsonb)
  from public.class_members m join public.classes c on c.id = m.class_id join public.profiles t on t.id = c.teacher_id
  where m.student_id = auth.uid()
$$;

create or replace function public.delete_my_account() returns void
language plpgsql security definer set search_path = public, auth as $$
begin
  if public.my_role() = 'owner' then raise exception 'The owner account cannot delete itself.'; end if;
  delete from auth.users where id = auth.uid();
end $$;

-- ---------------------------------------------------------------------
-- LMS: answers, progress, exams
-- ---------------------------------------------------------------------
-- one row per person and question: first and latest result (first try = what they knew; latest = what to revisit)
create or replace function public.qstate(uids uuid[], subj text[]) returns table (
  user_id uuid, qid text, subject text, topic text, subtopic text, first_ok boolean, last_ok boolean,
  n int, nc int, last_at timestamptz, first_choice text, last_choice text)
language sql stable security definer set search_path = public as $$
  select a.user_id, a.qid, q.subject, coalesce(q.topic, 'Other'), coalesce(q.meta ->> 'st', ''),
    (array_agg(a.ok order by a.at, a.id))[1], (array_agg(a.ok order by a.at desc, a.id desc))[1],
    count(*)::int, (count(*) filter (where a.ok))::int, max(a.at),
    (array_agg(a.choice order by a.at, a.id))[1], (array_agg(a.choice order by a.at desc, a.id desc))[1]
  from public.attempts a join public.questions q on q.id = a.qid
  where a.user_id = any (uids) and (subj is null or q.subject = any (subj))
  group by a.user_id, a.qid, q.subject, coalesce(q.topic, 'Other'), coalesce(q.meta ->> 'st', '')
$$;

-- one person's progress: by subject, topic and subtopic, with the questions to revisit, daily activity and exams
create or replace function public.progress_json(uid uuid, subj text[]) returns jsonb
language sql stable security definer set search_path = public as $$
  with s as (select * from public.qstate(array[uid], subj)),
  qs as (select subject, coalesce(topic, 'Other') topic, coalesce(meta ->> 'st', '') subtopic from public.questions where subj is null or subject = any (subj)),
  ord as (select sj, o from unnest(public.subject_list()) with ordinality t(sj, o))
  select jsonb_build_object(
    'subjects', coalesce((select jsonb_agg(jsonb_build_object('subject', t.subject, 'total', t.total, 'tried', coalesce(x.tried, 0), 'correct', coalesce(x.correct, 0),
        'wrong', coalesce(x.wrong, 0), 'retry', coalesce(x.retry, 0), 'attempts', coalesce(x.att, 0), 'last_at', x.last_at) order by ord.o)
      from (select subject, count(*) total from qs group by subject) t join ord on ord.sj = t.subject
      left join (select subject, count(*) tried, count(*) filter (where first_ok) correct, count(*) filter (where not first_ok) wrong,
                 count(*) filter (where not last_ok) retry, sum(n) att, max(last_at) last_at from s group by subject) x using (subject)), '[]'::jsonb),
    'topics', coalesce((select jsonb_agg(jsonb_build_object('subject', t.subject, 'topic', t.topic, 'total', t.total, 'tried', coalesce(x.tried, 0),
        'correct', coalesce(x.correct, 0), 'wrong', coalesce(x.wrong, 0), 'retry', coalesce(x.retry, 0), 'last_at', x.last_at) order by ord.o, t.total desc)
      from (select subject, topic, count(*) total from qs group by subject, topic) t join ord on ord.sj = t.subject
      left join (select subject, topic, count(*) tried, count(*) filter (where first_ok) correct, count(*) filter (where not first_ok) wrong,
                 count(*) filter (where not last_ok) retry, max(last_at) last_at from s group by subject, topic) x using (subject, topic)), '[]'::jsonb),
    'subtopics', coalesce((select jsonb_agg(jsonb_build_object('subject', t.subject, 'topic', t.topic, 'subtopic', t.subtopic, 'total', t.total,
        'tried', coalesce(x.tried, 0), 'correct', coalesce(x.correct, 0), 'wrong', coalesce(x.wrong, 0)) order by ord.o, t.topic, t.total desc)
      from (select subject, topic, subtopic, count(*) total from qs where subtopic <> '' group by subject, topic, subtopic) t join ord on ord.sj = t.subject
      left join (select subject, topic, subtopic, count(*) tried, count(*) filter (where first_ok) correct, count(*) filter (where not first_ok) wrong
                 from s group by subject, topic, subtopic) x using (subject, topic, subtopic)), '[]'::jsonb),
    'retry', coalesce((select jsonb_agg(qid order by last_at desc) from s where not last_ok), '[]'::jsonb),
    'daily', (select jsonb_agg(jsonb_build_object('day', g::date,
                 'n', (select count(*) from public.attempts a where a.user_id = uid and a.at >= g and a.at < g + interval '1 day' and (subj is null or a.subject = any (subj))),
                 'c', (select count(*) from public.attempts a where a.user_id = uid and a.at >= g and a.at < g + interval '1 day' and a.ok and (subj is null or a.subject = any (subj)))) order by g)
              from generate_series(date_trunc('day', now()) - interval '13 days', date_trunc('day', now()), interval '1 day') g),
    'exams', coalesce((select jsonb_agg(jsonb_build_object('at', e.at, 'n', e.n, 'answered', e.answered, 'correct', e.correct, 'secs', e.secs, 'descr', e.descr,
        'subject', e.subject, 'assignment', e.assignment_id is not null) order by e.at desc)
      from (select * from public.exams e where e.user_id = uid and (subj is null or e.subject = any (subj)) order by e.at desc limit 30) e), '[]'::jsonb),
    'minutes_7d', (select count(*) from public.events e where e.user_id = uid and e.type = 'heartbeat' and e.at > now() - interval '7 days'),
    'minutes_total', (select count(*) from public.events e where e.user_id = uid and e.type = 'heartbeat'))
$$;

create or replace function public.my_progress() returns jsonb
language sql stable security definer set search_path = public as $$
  select case when public.my_role() is null then null else public.progress_json(auth.uid(), null) end
$$;

-- a student's progress for their teacher (own subjects only), school admin (own school) or admins
create or replace function public.student_progress(p_user uuid) returns jsonb
language plpgsql stable security definer set search_path = public as $$
declare me public.profiles; t public.profiles; subj text[];
begin
  select * into me from public.profiles where id = auth.uid() and status = 'active';
  select * into t from public.profiles where id = p_user;
  if me.id is null or t.id is null then raise exception 'Not allowed'; end if;
  if me.id = t.id or me.role in ('owner', 'admin') or (me.role = 'school_admin' and t.school_id = me.school_id) then subj := null;
  elsif public.teaches_student(t.id) then subj := public.report_subjects(me.id);
  else raise exception 'Not allowed'; end if;
  return public.progress_json(t.id, subj) || jsonb_build_object('person', jsonb_build_object('id', t.id, 'display_name', t.display_name, 'username', t.username,
           'ref', t.ref, 'class_name', t.class_name, 'level', t.level), 'only_subjects', to_jsonb(subj));
end $$;

-- the caller's results per question, to restore progress on any device: {qid: {c, w, last, t}}
create or replace function public.my_answer_state() returns jsonb
language sql stable security definer set search_path = public as $$
  select coalesce(jsonb_object_agg(qid, jsonb_build_object('c', nc, 'w', n - nc, 'last', case when last_ok then 1 else 0 end,
           't', (extract(epoch from last_at) * 1000)::bigint)), '{}'::jsonb)
  from public.qstate(array[auth.uid()], null)
$$;

-- practice answers from the browser, in batches: [{cid, qid, choice, ok, secs, client_at}]
create or replace function public.record_answers(p_items jsonb) returns int
language plpgsql security definer set search_path = public as $$
declare uid uuid := auth.uid(); act boolean; demo boolean; fs text[]; asg text[]; it jsonb; q public.questions; n int := 0; ca timestamptz;
begin
  select status = 'active', demo_until > now() into act, demo from public.profiles where id = uid;
  if not coalesce(act, false) then raise exception 'Not signed in'; end if;
  fs := public.full_subjects(uid); asg := public.assigned_qids(uid);
  for it in select x from jsonb_array_elements(coalesce(p_items, '[]'::jsonb)) x limit 300 loop
    select * into q from public.questions where id = it ->> 'qid';
    if q.id is null or not (q.subject = any (fs) or (demo and q.is_demo) or q.id = any (asg)) then continue; end if;
    begin ca := (it ->> 'client_at')::timestamptz; exception when others then ca := null; end;
    insert into public.attempts (user_id, cid, qid, subject, choice, ok, secs, mode, client_at)
    values (uid, left(it ->> 'cid', 40), q.id, q.subject, left(upper(it ->> 'choice'), 2),
            public.answer_ok(q, it ->> 'choice', (it ->> 'ok')::boolean),
            least(greatest(coalesce((it ->> 'secs')::int, 0), 0), 7200), 'practice', ca)
    on conflict (user_id, cid) do nothing;
    if found then n := n + 1; end if;
  end loop;
  return n;
end $$;

-- a finished online exam or assignment: the server marks it, stores every answer, the exam and (for an assignment) the submission
create or replace function public.submit_exam(p_qids text[], p_answers jsonb, p_secs int, p_desc text, p_assignment uuid default null, p_session text default null)
returns jsonb language plpgsql security definer set search_path = public as $$
declare uid uuid := auth.uid(); act boolean; demo boolean; fs text[]; asg text[]; a public.assignments; sb public.submissions;
        qid text; ch text; q public.questions; okv boolean; n int; c int := 0; answered int := 0; md text; rf text; subj text;
begin
  select status = 'active', demo_until > now() into act, demo from public.profiles where id = uid;
  if not coalesce(act, false) then raise exception 'Not signed in'; end if;
  fs := public.full_subjects(uid); asg := public.assigned_qids(uid);
  if p_assignment is not null then
    select * into a from public.assignments where id = p_assignment;
    if a.id is null or not exists (select 1 from public.class_members where class_id = a.class_id and student_id = uid) then raise exception 'This assignment is not for you.'; end if;
    select * into sb from public.submissions where assignment_id = a.id and student_id = uid;
    if sb.assignment_id is not null then return jsonb_build_object('n', sb.total, 'answered', sb.answered, 'correct', sb.correct, 'already', true); end if;
    p_qids := a.qids; md := 'assignment'; rf := a.id::text;
  else
    md := 'exam'; rf := left(coalesce(p_session, ''), 40);
  end if;
  n := coalesce(array_length(p_qids, 1), 0);
  if n = 0 or n > 200 then raise exception 'An exam needs 1 to 200 questions.'; end if;
  foreach qid in array p_qids loop
    ch := upper(nullif(trim(coalesce(p_answers ->> qid, '')), ''));
    if ch is null then continue; end if;
    select * into q from public.questions where id = qid;
    if q.id is null then continue; end if;
    if md = 'exam' and not (q.subject = any (fs) or (demo and q.is_demo) or q.id = any (asg)) then continue; end if;
    okv := public.answer_ok(q, ch, false);
    insert into public.attempts (user_id, qid, subject, choice, ok, mode, ref) values (uid, q.id, q.subject, left(ch, 2), okv, md, rf);
    answered := answered + 1; if okv then c := c + 1; end if;
  end loop;
  select case when count(distinct subject) = 1 then min(subject) else 'Mixed' end into subj from public.questions where id = any (p_qids);
  insert into public.exams (user_id, n, answered, correct, secs, descr, subject, qids, assignment_id)
  values (uid, n, answered, c, least(greatest(coalesce(p_secs, 0), 0), 86400), left(coalesce(p_desc, a.title), 200), subj, p_qids, a.id);
  if a.id is not null then
    insert into public.submissions (assignment_id, student_id, total, answered, correct, secs, answers)
    values (a.id, uid, n, answered, c, least(greatest(coalesce(p_secs, 0), 0), 86400), coalesce(p_answers, '{}'::jsonb));
  end if;
  return jsonb_build_object('n', n, 'answered', answered, 'correct', c);
end $$;

-- ---------------------------------------------------------------------
-- LMS: assignments
-- ---------------------------------------------------------------------
create or replace function public.class_assignments_json(cid uuid) returns jsonb
language sql stable security definer set search_path = public as $$
  select coalesce(jsonb_agg(jsonb_build_object('id', a.id, 'title', a.title, 'subject', a.subject, 'n', cardinality(a.qids), 'qids', to_jsonb(a.qids),
      'due_at', a.due_at, 'time_limit', a.time_limit, 'created_at', a.created_at,
      'students', (select count(*) from public.class_members m where m.class_id = a.class_id),
      'submitted', (select count(*) from public.submissions s join public.class_members m on m.student_id = s.student_id and m.class_id = a.class_id where s.assignment_id = a.id),
      'avg', (select round(100.0 * avg(s.correct::numeric / nullif(s.total, 0))) from public.submissions s where s.assignment_id = a.id))
    order by a.created_at desc), '[]'::jsonb)
  from public.assignments a where a.class_id = cid
$$;

create or replace function public.create_assignment(p_class uuid, p_title text, p_qids text[], p_due timestamptz, p_time_limit int) returns jsonb
language plpgsql security definer set search_path = public as $$
declare c public.classes; ids text[]; subj text[]; bad text; a public.assignments; staff boolean := public.is_staff();
begin
  select * into c from public.classes where id = p_class;
  if c.id is null or not (c.teacher_id = auth.uid() or staff) then raise exception 'Not allowed'; end if;
  select coalesce(array_agg(x order by o), '{}') into ids from (select x, min(o) o from unnest(p_qids) with ordinality t(x, o) group by x) y;
  if cardinality(ids) = 0 or cardinality(ids) > 100 then raise exception 'An assignment needs 1 to 100 questions.'; end if;
  subj := case when staff then public.subject_list() else public.report_subjects(auth.uid()) end;
  select string_agg(x, ', ') into bad from unnest(ids) x
   where not exists (select 1 from public.questions q where q.id = x and q.subject = any (subj) and jsonb_typeof(q.body -> 'o') = 'array' and public.can_see_question(auth.uid(), q.id));
  if bad is not null then raise exception 'These questions cannot be assigned (not multiple choice, not in your subjects, or not open to you): %', left(bad, 300); end if;
  insert into public.assignments (class_id, teacher_id, title, subject, qids, due_at, time_limit)
  values (c.id, auth.uid(), coalesce(nullif(trim(p_title), ''), 'Assignment'),
          (select case when count(distinct subject) = 1 then min(subject) else 'Mixed' end from public.questions where id = any (ids)),
          ids, p_due, nullif(greatest(coalesce(p_time_limit, 0), 0), 0))
  returning * into a;
  return to_jsonb(a);
end $$;

create or replace function public.delete_assignment(p_id uuid) returns void
language plpgsql security definer set search_path = public as $$
begin
  if not exists (select 1 from public.assignments where id = p_id and (teacher_id = auth.uid() or public.is_staff())) then raise exception 'Not allowed'; end if;
  delete from public.assignments where id = p_id;
end $$;

-- teacher's view of one assignment: every student's result and every question's answers
create or replace function public.assignment_report(p_id uuid) returns jsonb
language plpgsql stable security definer set search_path = public as $$
declare a public.assignments;
begin
  select * into a from public.assignments where id = p_id;
  if a.id is null or not (a.teacher_id = auth.uid() or public.is_staff()) then raise exception 'Not allowed'; end if;
  return jsonb_build_object(
    'assignment', to_jsonb(a) || jsonb_build_object('class', (select name from public.classes where id = a.class_id)),
    'students', coalesce((select jsonb_agg(jsonb_build_object('id', p.id, 'display_name', p.display_name, 'username', p.username,
        'submitted_at', s.submitted_at, 'correct', s.correct, 'answered', s.answered, 'total', s.total, 'secs', s.secs,
        'late', a.due_at is not null and s.submitted_at > a.due_at) order by s.submitted_at is null, p.display_name)
      from public.class_members m join public.profiles p on p.id = m.student_id
      left join public.submissions s on s.assignment_id = a.id and s.student_id = p.id where m.class_id = a.class_id), '[]'::jsonb),
    'questions', coalesce((select jsonb_agg(jsonb_build_object('qid', x, 'answer', q.body ->> 'a', 'topic', q.topic,
        'correct', (select count(*) from public.submissions s where s.assignment_id = a.id and upper(s.answers ->> x) = upper(q.body ->> 'a')),
        'wrong', (select count(*) from public.submissions s where s.assignment_id = a.id and coalesce(s.answers ->> x, '') <> '' and upper(s.answers ->> x) <> upper(q.body ->> 'a')),
        'blank', (select count(*) from public.submissions s where s.assignment_id = a.id and coalesce(s.answers ->> x, '') = ''),
        'choices', (select coalesce(jsonb_object_agg(ch, k), '{}'::jsonb) from (select upper(s.answers ->> x) ch, count(*) k from public.submissions s
                    where s.assignment_id = a.id and coalesce(s.answers ->> x, '') <> '' group by 1) y)) order by o)
      from unnest(a.qids) with ordinality t(x, o) join public.questions q on q.id = x), '[]'::jsonb));
end $$;

create or replace function public.my_assignments() returns jsonb
language sql stable security definer set search_path = public as $$
  select coalesce(jsonb_agg(jsonb_build_object('id', a.id, 'title', a.title, 'subject', a.subject, 'qids', to_jsonb(a.qids), 'n', cardinality(a.qids),
      'due_at', a.due_at, 'time_limit', a.time_limit, 'class', c.name, 'teacher', t.display_name, 'created_at', a.created_at,
      'submitted_at', s.submitted_at, 'correct', s.correct, 'answered', s.answered, 'total', s.total)
    order by s.submitted_at is not null, a.due_at nulls last, a.created_at desc), '[]'::jsonb)
  from public.assignments a
  join public.class_members m on m.class_id = a.class_id and m.student_id = auth.uid()
  join public.classes c on c.id = a.class_id join public.profiles t on t.id = c.teacher_id
  left join public.submissions s on s.assignment_id = a.id and s.student_id = auth.uid()
$$;

-- ---------------------------------------------------------------------
-- LMS: class and school reports
-- ---------------------------------------------------------------------
create or replace function public.class_report(p_class uuid) returns jsonb
language plpgsql stable security definer set search_path = public as $$
declare c public.classes; subj text[]; ids uuid[];
begin
  select * into c from public.classes where id = p_class;
  if c.id is null or not (c.teacher_id = auth.uid() or public.is_staff()) then raise exception 'Not allowed'; end if;
  subj := case when public.is_staff() then public.subject_list() else coalesce(public.report_subjects(auth.uid()), '{}') end;
  select coalesce(array_agg(student_id), '{}') into ids from public.class_members where class_id = c.id;
  return jsonb_build_object(
    'class', jsonb_build_object('id', c.id, 'name', c.name, 'join_code', c.join_code),
    'subjects', to_jsonb(subj),
    'students', coalesce((select jsonb_agg(jsonb_build_object('id', p.id, 'display_name', p.display_name, 'username', p.username, 'ref', p.ref,
        'class_name', p.class_name, 'level', p.level, 'access', public.access_of(p.id), 'joined_at', m.joined_at,
        'subs', (select coalesce(jsonb_object_agg(k, v), '{}'::jsonb) from jsonb_each(public.subs_of(p.id)) e(k, v) where k = any (subj)),
        'last_active', greatest(p.last_seen, (select max(a.at) from public.attempts a where a.user_id = p.id)),
        'minutes_7d', (select count(*) from public.events e where e.user_id = p.id and e.type = 'heartbeat' and e.at > now() - interval '7 days'),
        'by_subject', coalesce((select jsonb_object_agg(x.subject, jsonb_build_object('tried', x.tried, 'correct', x.correct, 'wrong', x.wrong, 'retry', x.retry)) from (
            select subject, count(*) tried, count(*) filter (where first_ok) correct, count(*) filter (where not first_ok) wrong, count(*) filter (where not last_ok) retry
            from public.qstate(array[p.id], subj) group by subject) x), '{}'::jsonb))
      order by p.display_name) from public.class_members m join public.profiles p on p.id = m.student_id where m.class_id = c.id), '[]'::jsonb),
    'topics', coalesce((select jsonb_agg(jsonb_build_object('subject', t.subject, 'topic', t.topic, 'total', t.total) order by coalesce(array_position(subj, t.subject), 99), t.total desc)
      from (select subject, coalesce(topic, 'Other') topic, count(*) total from public.questions where subject = any (subj) group by 1, 2) t), '[]'::jsonb),
    'cells', coalesce((select jsonb_agg(jsonb_build_object('u', x.user_id, 's', x.subject, 't', x.topic, 'tried', x.tried, 'correct', x.correct)) from (
        select user_id, subject, topic, count(*) tried, count(*) filter (where first_ok) correct from public.qstate(ids, subj) group by 1, 2, 3) x), '[]'::jsonb),
    'assignments', public.class_assignments_json(c.id));
end $$;

-- every question the class has answered: how many got it right first time, who chose what
create or replace function public.class_questions(p_class uuid) returns jsonb
language plpgsql stable security definer set search_path = public as $$
declare c public.classes; subj text[]; ids uuid[];
begin
  select * into c from public.classes where id = p_class;
  if c.id is null or not (c.teacher_id = auth.uid() or public.is_staff()) then raise exception 'Not allowed'; end if;
  subj := case when public.is_staff() then public.subject_list() else coalesce(public.report_subjects(auth.uid()), '{}') end;
  select coalesce(array_agg(student_id), '{}') into ids from public.class_members where class_id = c.id;
  return coalesce((select jsonb_agg(y.j order by (y.j ->> 'wrong')::int desc, (y.j ->> 'tried')::int desc, y.j ->> 'qid') from (
    select jsonb_build_object('qid', qid, 'subject', subject, 'topic', topic, 'subtopic', subtopic, 'tried', count(*),
      'correct', count(*) filter (where first_ok), 'wrong', count(*) filter (where not first_ok), 'retry', count(*) filter (where not last_ok),
      'who', jsonb_agg(jsonb_build_object('u', user_id, 'ok', first_ok, 'last', last_ok, 'ch', first_choice, 'n', n))) j
    from public.qstate(ids, subj) group by qid, subject, topic, subtopic) y), '[]'::jsonb);
end $$;

-- school admin: every member's work by subject, and the school's topics
create or replace function public.school_report() returns jsonb
language plpgsql stable security definer set search_path = public as $$
declare sid uuid; ids uuid[];
begin
  if public.my_role() <> 'school_admin' then raise exception 'Not allowed'; end if;
  select school_id into sid from public.profiles where id = auth.uid();
  select coalesce(array_agg(id), '{}') into ids from public.profiles where school_id = sid and school_status = 'approved' and role = 'student';
  return jsonb_build_object(
    'subjects', to_jsonb(public.subject_list()),
    'members', coalesce((select jsonb_agg(jsonb_build_object('id', p.id, 'display_name', p.display_name, 'username', p.username, 'class_name', p.class_name,
        'level', p.level, 'seat', p.seat, 'subjects', to_jsonb(p.subjects),
        'last_active', greatest(p.last_seen, (select max(a.at) from public.attempts a where a.user_id = p.id)),
        'minutes_7d', (select count(*) from public.events e where e.user_id = p.id and e.type = 'heartbeat' and e.at > now() - interval '7 days'),
        'by_subject', coalesce((select jsonb_object_agg(x.subject, jsonb_build_object('tried', x.tried, 'correct', x.correct, 'wrong', x.wrong)) from (
            select subject, count(*) tried, count(*) filter (where first_ok) correct, count(*) filter (where not first_ok) wrong
            from public.qstate(array[p.id], null) group by subject) x), '{}'::jsonb)) order by p.class_name nulls last, p.display_name)
      from public.profiles p where p.id = any (ids)), '[]'::jsonb),
    'topics', coalesce((select jsonb_agg(jsonb_build_object('subject', t.subject, 'topic', t.topic, 'total', t.total, 'students', coalesce(x.students, 0),
        'tried', coalesce(x.tried, 0), 'correct', coalesce(x.correct, 0)) order by coalesce(array_position(public.subject_list(), t.subject), 99), t.total desc)
      from (select subject, coalesce(topic, 'Other') topic, count(*) total from public.questions group by 1, 2) t
      left join (select subject, topic, count(distinct user_id) students, count(*) tried, count(*) filter (where first_ok) correct
                 from public.qstate(ids, null) group by 1, 2) x using (subject, topic)), '[]'::jsonb),
    'classes', coalesce((select jsonb_agg(jsonb_build_object('name', c.name, 'teacher', t.display_name, 'students', (select count(*) from public.class_members m where m.class_id = c.id)) order by c.name)
      from public.classes c join public.profiles t on t.id = c.teacher_id where t.school_id = sid), '[]'::jsonb));
end $$;

-- ---------------------------------------------------------------------
-- Usage statistics (one heartbeat = one active minute)
-- ---------------------------------------------------------------------
create or replace function public.user_stats(uids uuid[]) returns table (
  user_id uuid, minutes_7d bigint, minutes_total bigint, answers bigint, correct bigint, views bigint,
  logins bigint, exams bigint, last_active timestamptz)
language sql stable security definer set search_path = public as $$
  select u,
         (select count(*) from public.events e where e.user_id = u and e.type = 'heartbeat' and e.at > now() - interval '7 days'),
         (select count(*) from public.events e where e.user_id = u and e.type = 'heartbeat'),
         (select count(*) from public.attempts a where a.user_id = u),
         (select count(*) from public.attempts a where a.user_id = u and a.ok),
         (select count(*) from public.events e where e.user_id = u and e.type = 'view_question'),
         (select count(*) from public.events e where e.user_id = u and e.type = 'login'),
         (select count(*) from public.exams x where x.user_id = u),
         greatest((select max(e.at) from public.events e where e.user_id = u), (select max(a.at) from public.attempts a where a.user_id = u))
  from unnest(uids) u
$$;

create or replace function public.people_rows(ids uuid[]) returns jsonb
language sql stable security definer set search_path = public as $$
  select coalesce(jsonb_agg(jsonb_build_object(
    'id', p.id, 'username', p.username, 'ref', p.ref, 'display_name', p.display_name, 'role', p.role, 'status', p.status,
    'level', p.level, 'class_name', p.class_name, 'subjects', to_jsonb(p.subjects), 'phone', p.phone,
    'school', s.name, 'school_id', p.school_id, 'school_status', p.school_status, 'seat', p.seat,
    'access', public.access_of(p.id), 'demo_until', p.demo_until, 'full_until', public.full_until_of(p.id), 'subs', public.subs_of(p.id),
    'created_at', p.created_at, 'last_seen', p.last_seen,
    'minutes_7d', st.minutes_7d, 'minutes_total', st.minutes_total, 'answers', st.answers, 'correct', st.correct,
    'views', st.views, 'logins', st.logins, 'exams', st.exams, 'last_active', st.last_active,
    'pending_code', exists (select 1 from public.access_codes c where c.for_user = p.id and not c.revoked and c.uses < c.max_uses),
    'pw_request', (select jsonb_build_object('id', w.id, 'contact', w.contact, 'note', w.note, 'match', w.guess_match, 'at', w.created_at)
                   from public.password_requests w where w.user_id = p.id and w.status = 'open' order by w.created_at desc limit 1),
    'has_recovery', exists (select 1 from public.recovery_codes rc where rc.user_id = p.id),
    'request', (select jsonb_build_object('id', r.id, 'contact', r.contact, 'note', r.note, 'subjects', to_jsonb(r.subjects), 'at', r.created_at)
                from public.access_requests r where r.user_id = p.id and r.status = 'open' order by r.created_at desc limit 1)
  ) order by p.created_at desc), '[]'::jsonb)
  from public.profiles p left join public.schools s on s.id = p.school_id
  left join public.user_stats(ids) st on st.user_id = p.id
  where p.id = any (ids)
$$;

-- ---------------------------------------------------------------------
-- Owner / admin
-- ---------------------------------------------------------------------
create or replace function public.admin_overview() returns jsonb
language plpgsql stable security definer set search_path = public as $$
begin
  if not public.is_staff() then raise exception 'Not allowed'; end if;
  return jsonb_build_object(
    'users', (select count(*) from public.profiles),
    'by_role', (select jsonb_object_agg(role, n) from (select role, count(*) n from public.profiles group by role) x),
    'by_access', (select jsonb_object_agg(a, n) from (select public.access_of(id) a, count(*) n from public.profiles group by 1) x),
    'new_7d', (select count(*) from public.profiles where created_at > now() - interval '7 days'),
    'active_today', (select count(distinct user_id) from public.events where at > date_trunc('day', now())),
    'active_7d', (select count(distinct user_id) from public.events where at > now() - interval '7 days'),
    'minutes_7d', (select count(*) from public.events where type = 'heartbeat' and at > now() - interval '7 days'),
    'answers_7d', (select count(*) from public.attempts where at > now() - interval '7 days'),
    'open_requests', (select count(*) from public.access_requests where status = 'open') + (select count(*) from public.password_requests where status = 'open'),
    'password_requests', (select count(*) from public.password_requests where status = 'open'),
    'pending_schools', (select count(*) from public.schools where status = 'pending'),
    'expiring_7d', (select count(distinct user_id) from public.subscriptions where until between now() and now() + interval '7 days'),
    'codes', (select jsonb_build_object('made', count(*), 'used', coalesce(sum(uses), 0)) from public.access_codes),
    'by_subject', (select jsonb_agg(jsonb_build_object('subject', sj,
         'members', (select count(*) from public.profiles p where sj = any (p.subjects) and p.role not in ('owner', 'admin')),
         'paid', (select count(*) from public.subscriptions u where u.subject = sj and u.until > now()),
         'school_paid', (select count(*) from public.school_subs x where x.subject = sj and x.until > now()),
         'answers_7d', (select count(*) from public.attempts a where a.subject = sj and a.at > now() - interval '7 days'),
         'questions', (select count(*) from public.questions q where q.subject = sj)) order by o)
       from unnest(public.subject_list()) with ordinality t(sj, o)),
    'daily', (select coalesce(jsonb_agg(jsonb_build_object('day', d, 'active', a, 'new', n, 'minutes', m, 'answers', an) order by d), '[]'::jsonb) from (
               select g::date d,
                 (select count(distinct user_id) from public.events e where e.at >= g and e.at < g + interval '1 day') a,
                 (select count(*) from public.profiles p where p.created_at >= g and p.created_at < g + interval '1 day') n,
                 (select count(*) from public.events e where e.type = 'heartbeat' and e.at >= g and e.at < g + interval '1 day') m,
                 (select count(*) from public.attempts x where x.at >= g and x.at < g + interval '1 day') an
               from generate_series(date_trunc('day', now()) - interval '13 days', date_trunc('day', now()), interval '1 day') g) x));
end $$;

create or replace function public.admin_people(p_filter text default 'all') returns jsonb
language plpgsql stable security definer set search_path = public as $$
declare ids uuid[];
begin
  if not public.is_staff() then raise exception 'Not allowed'; end if;
  select array_agg(id) into ids from public.profiles p where case p_filter
    when 'requests' then exists (select 1 from public.access_requests r where r.user_id = p.id and r.status = 'open')
                      or exists (select 1 from public.password_requests w where w.user_id = p.id and w.status = 'open')
    when 'demo' then public.access_of(p.id) = 'demo'
    when 'expired' then public.access_of(p.id) = 'expired'
    when 'full' then public.access_of(p.id) = 'full' and p.role not in ('owner', 'admin')
    when 'expiring' then exists (select 1 from public.subscriptions u where u.user_id = p.id and u.until between now() and now() + interval '7 days')
    when 'new' then p.created_at > now() - interval '7 days'
    when 'blocked' then p.status = 'blocked'
    else true end;
  return public.people_rows(coalesce(ids, '{}'));
end $$;

create or replace function public.admin_set_role(p_users uuid[], p_role text) returns int
language plpgsql security definer set search_path = public as $$
declare n int := 0; u uuid; me text := public.my_role();
begin
  if me not in ('owner', 'admin') then raise exception 'Not allowed'; end if;
  if p_role not in ('admin', 'school_admin', 'teacher', 'student') then raise exception 'Unknown role'; end if;
  if p_role = 'admin' and me <> 'owner' then raise exception 'Only the owner can make admins.'; end if;
  foreach u in array p_users loop
    if public.can_manage(u) then update public.profiles set role = p_role where id = u; n := n + 1; end if;
  end loop;
  return n;
end $$;

create or replace function public.admin_set_status(p_users uuid[], p_status text) returns int
language plpgsql security definer set search_path = public as $$
declare n int := 0; u uuid;
begin
  if not public.is_staff() then raise exception 'Not allowed'; end if;
  if p_status not in ('active', 'blocked') then raise exception 'Unknown status'; end if;
  foreach u in array p_users loop
    if public.can_manage(u) then update public.profiles set status = p_status where id = u; n := n + 1; end if;
  end loop;
  return n;
end $$;

-- p_mode: 'add' (days on top of the time left), 'set' (exact end date), 'end' (stop now), 'demo' (extend the demo by days)
-- p_subjects: the subjects to change (null = every subject)
create or replace function public.admin_set_subscription(p_users uuid[], p_mode text, p_days int, p_until timestamptz, p_note text default null, p_subjects text[] default null)
returns int language plpgsql security definer set search_path = public as $$
declare n int := 0; u uuid; o timestamptz; nw timestamptz; sj text;
        subj text[] := coalesce(nullif(public.clean_subjects(p_subjects), '{}'), public.subject_list());
begin
  if not public.is_staff() then raise exception 'Not allowed'; end if;
  if p_mode not in ('add', 'set', 'end', 'demo') then raise exception 'Unknown mode'; end if;
  foreach u in array p_users loop
    if not public.can_manage(u) then continue; end if;
    if p_mode = 'demo' then
      select demo_until into o from public.profiles where id = u;
      nw := greatest(o, now()) + make_interval(days => coalesce(p_days, 3));
      update public.profiles set demo_until = nw where id = u;
      insert into public.subscription_log (user_id, source, old_until, new_until, by_user, note) values (u, 'demo', o, nw, auth.uid(), p_note);
    else
      foreach sj in array subj loop
        select until into o from public.subscriptions where user_id = u and subject = sj;
        if p_mode = 'end' and o is null then continue; end if;
        nw := case p_mode when 'add' then greatest(coalesce(o, now()), now()) + make_interval(days => coalesce(p_days, 0))
                          when 'set' then p_until else least(coalesce(o, now()), now()) end;
        if nw is null then continue; end if;
        insert into public.subscriptions (user_id, subject, until) values (u, sj, nw)
          on conflict (user_id, subject) do update set until = excluded.until, updated_at = now();
        insert into public.subscription_log (user_id, subject, source, old_until, new_until, by_user, note) values (u, sj, 'manual', o, nw, auth.uid(), p_note);
      end loop;
      if p_mode in ('add', 'set') then
        update public.profiles set subjects = public.clean_subjects(subjects || subj) where id = u and role = 'student' and cardinality(subj) < cardinality(public.subject_list());
      end if;
    end if;
    n := n + 1;
  end loop;
  return n;
end $$;

-- codes: either general (p_users empty: p_count codes to hand out) or one personal code per listed user (shown on their screen)
-- p_subjects: null = every subject; p_as_requested: personal codes open the subjects each person asked for (every subject if they did not say)
create or replace function public.admin_make_codes(p_plan text, p_days int, p_count int, p_max_uses int, p_seats int,
                                                   p_expires timestamptz, p_note text, p_users uuid[] default '{}',
                                                   p_subjects text[] default null, p_as_requested boolean default false)
returns table (code text, for_user uuid, username text, subjects text[])
language plpgsql security definer set search_path = public as $$
declare i int; c text; u uuid; subj text[] := nullif(public.clean_subjects(p_subjects), '{}'); s2 text[];
begin
  if not public.is_staff() then raise exception 'Not allowed'; end if;
  if p_plan not in ('student', 'teacher', 'school', 'any') then raise exception 'Unknown plan'; end if;
  if coalesce(p_days, 0) < 1 then raise exception 'Days must be at least 1'; end if;
  if coalesce(array_length(p_users, 1), 0) > 0 then
    foreach u in array p_users loop
      if not public.can_manage(u) then continue; end if;
      s2 := case when p_as_requested then (select nullif(public.clean_subjects(r.subjects), '{}') from public.access_requests r
                                           where r.user_id = u and r.status = 'open' order by r.created_at desc limit 1) else subj end;
      c := 'GRB-' || public.random_token(4) || '-' || public.random_token(4);
      insert into public.access_codes (code_hash, code_plain, hint, plan, subjects, days, seats, max_uses, for_user, expires_at, note, created_by)
      values (public.code_hash(c), c, right(c, 4), 'any', s2, p_days, coalesce(p_seats, 0), 1, u, p_expires, p_note, auth.uid());
      update public.access_requests set status = 'done', handled_by = auth.uid(), handled_at = now() where user_id = u and status = 'open';
      code := c; for_user := u; username := (select x.username from public.profiles x where x.id = u); subjects := s2; return next;
    end loop;
  else
    for i in 1 .. least(greatest(coalesce(p_count, 1), 1), 500) loop
      c := 'GRB-' || public.random_token(4) || '-' || public.random_token(4);
      insert into public.access_codes (code_hash, hint, plan, subjects, days, seats, max_uses, expires_at, note, created_by)
      values (public.code_hash(c), right(c, 4), p_plan, subj, p_days, coalesce(p_seats, 0), greatest(coalesce(p_max_uses, 1), 1), p_expires, p_note, auth.uid());
      code := c; for_user := null; username := null; subjects := subj; return next;
    end loop;
  end if;
end $$;

create or replace function public.admin_codes() returns jsonb
language plpgsql stable security definer set search_path = public as $$
begin
  if not public.is_staff() then raise exception 'Not allowed'; end if;
  return coalesce((select jsonb_agg(jsonb_build_object(
      'id', c.id, 'hint', c.hint, 'code', c.code_plain, 'plan', c.plan, 'subjects', to_jsonb(c.subjects), 'days', c.days, 'seats', c.seats,
      'max_uses', c.max_uses, 'uses', c.uses, 'revoked', c.revoked, 'expires_at', c.expires_at, 'note', c.note,
      'created_at', c.created_at, 'for', (select username from public.profiles where id = c.for_user),
      'used_by', (select jsonb_agg(jsonb_build_object('user', p.username, 'at', r.at)) from public.redemptions r
                  left join public.profiles p on p.id = r.user_id where r.code_id = c.id))
    order by c.created_at desc) from public.access_codes c), '[]'::jsonb);
end $$;

create or replace function public.admin_revoke_codes(p_ids uuid[]) returns int
language plpgsql security definer set search_path = public as $$
declare n int;
begin
  if not public.is_staff() then raise exception 'Not allowed'; end if;
  update public.access_codes set revoked = true where id = any (p_ids) and uses < max_uses;
  get diagnostics n = row_count; return n;
end $$;

create or replace function public.admin_requests_done(p_ids bigint[], p_status text) returns int
language plpgsql security definer set search_path = public as $$
declare n int;
begin
  if not public.is_staff() then raise exception 'Not allowed'; end if;
  update public.access_requests set status = p_status, handled_by = auth.uid(), handled_at = now() where id = any (p_ids);
  get diagnostics n = row_count; return n;
end $$;

create or replace function public.admin_schools() returns jsonb
language plpgsql stable security definer set search_path = public as $$
begin
  if not public.is_staff() then raise exception 'Not allowed'; end if;
  return coalesce((select jsonb_agg(to_jsonb(s) || jsonb_build_object(
      'subs', coalesce((select jsonb_object_agg(x.subject, x.until) from public.school_subs x where x.school_id = s.id), '{}'::jsonb),
      'members', (select count(*) from public.profiles p where p.school_id = s.id),
      'pending', (select count(*) from public.profiles p where p.school_id = s.id and p.school_status = 'pending'),
      'used_seats', (select count(*) from public.profiles p where p.school_id = s.id and p.seat and p.role in ('student', 'teacher')),
      'admin', (select username from public.profiles p where p.school_id = s.id and p.role = 'school_admin' limit 1))
    order by s.status = 'pending' desc, s.created_at desc) from public.schools s), '[]'::jsonb);
end $$;

-- approve / reject schools; set seats; set the end date for some or all subjects
create or replace function public.admin_school_set(p_ids uuid[], p_status text, p_until timestamptz default null, p_seats int default null, p_subjects text[] default null)
returns int language plpgsql security definer set search_path = public as $$
declare n int; sid uuid; sj text; o timestamptz; subj text[] := coalesce(nullif(public.clean_subjects(p_subjects), '{}'), public.subject_list());
begin
  if not public.is_staff() then raise exception 'Not allowed'; end if;
  update public.schools set
    status = coalesce(p_status, status),
    decided_at = case when p_status is not null then now() else decided_at end,
    decided_by = case when p_status is not null then auth.uid() else decided_by end,
    seats = coalesce(p_seats, seats)
  where id = any (p_ids);
  get diagnostics n = row_count;
  if p_until is not null then
    foreach sid in array p_ids loop
      foreach sj in array subj loop
        select until into o from public.school_subs where school_id = sid and subject = sj;
        insert into public.school_subs (school_id, subject, until) values (sid, sj, p_until) on conflict (school_id, subject) do update set until = excluded.until;
        insert into public.subscription_log (school_id, subject, source, old_until, new_until, by_user, note) values (sid, sj, 'manual', o, p_until, auth.uid(), 'school end date');
      end loop;
    end loop;
  end if;
  return n;
end $$;

create or replace function public.admin_settings_set(p_key text, p_value jsonb) returns void
language plpgsql security definer set search_path = public as $$
begin
  if not public.is_staff() then raise exception 'Not allowed'; end if;
  insert into public.settings (key, value) values (p_key, p_value) on conflict (key) do update set value = excluded.value;
end $$;

-- demo set: in every subject, the most common topics, a mix of difficulties
create or replace function public.admin_rebuild_demo(p_topics int, p_per_subject int) returns int
language plpgsql security definer set search_path = public as $$
declare n int;
begin
  if not public.is_staff() then raise exception 'Not allowed'; end if;
  perform public.admin_settings_set('demo_topics_per_subject', to_jsonb(p_topics));
  perform public.admin_settings_set('demo_questions_per_subject', to_jsonb(p_per_subject));
  update public.questions set is_demo = false where is_demo;
  with top as (
    select subject, topic from (
      select subject, topic, row_number() over (partition by subject order by count(*) desc, topic) rk
      from public.questions where topic is not null group by subject, topic) t where rk <= p_topics),
  cand as (
    select q.id, q.subject, q.topic, row_number() over (partition by q.subject, q.topic order by md5(q.id)) rn
    from public.questions q join top on top.subject = q.subject and top.topic = q.topic
    where jsonb_typeof(q.body -> 'o') = 'array' and jsonb_array_length(q.body -> 'o') > 0),
  pick as (select id, row_number() over (partition by subject order by rn, topic) rk from cand)
  update public.questions q set is_demo = true from pick where pick.id = q.id and pick.rk <= p_per_subject;
  get diagnostics n = row_count; return n;
end $$;

-- password reset for people the caller may manage (owner, admin, or a school admin for own school)
create or replace function public.reset_password(p_user uuid, p_password text) returns void
language plpgsql security definer set search_path = public, auth as $$
begin
  if not public.can_manage(p_user) then raise exception 'Not allowed'; end if;
  if length(coalesce(p_password, '')) < 6 then raise exception 'The password needs at least 6 characters.'; end if;
  update auth.users set encrypted_password = extensions.crypt(p_password, extensions.gen_salt('bf')), updated_at = now() where id = p_user;
  update public.profiles set must_change_pw = false, temp_pw_until = null where id = p_user;
  update public.password_requests set status = 'done', handled_by = auth.uid(), handled_at = now() where user_id = p_user and status = 'open';
  if to_regclass('auth.sessions') is not null then execute 'delete from auth.sessions where user_id = $1' using p_user; end if;
end $$;

-- who may answer someone's password request: whoever manages them, or the teacher of a student who asked
create or replace function public.can_reset(target uuid) returns boolean
language sql stable security definer set search_path = public as $$
  select public.can_manage(target) or (public.my_role() is not null and exists (
    select 1 from public.profiles t where t.id = target and t.role = 'student' and public.teaches_student(target)
      and exists (select 1 from public.password_requests w where w.user_id = target and w.status = 'open')))
$$;

-- does a remembered password match the current one or an earlier one? (the password itself is never stored or shown)
create or replace function public.password_guess(uid uuid, guess text) returns text
language sql stable security definer set search_path = public, auth as $$
  select case
    when coalesce(guess, '') = '' then 'empty'
    when exists (select 1 from auth.users u where u.id = uid and u.encrypted_password is not null and u.encrypted_password = extensions.crypt(guess, u.encrypted_password)) then 'current'
    when exists (select 1 from public.password_history h where h.user_id = uid and h.hash = extensions.crypt(guess, h.hash)) then 'earlier'
    else 'none' end
$$;

-- open password requests the caller can answer: students for their teachers, members for their school admin, everyone for the owner and admins
create or replace function public.pw_requests_for_me() returns jsonb
language sql stable security definer set search_path = public as $$
  select coalesce(jsonb_agg(jsonb_build_object('id', w.id, 'user_id', p.id, 'display_name', p.display_name, 'username', p.username, 'ref', p.ref,
      'role', p.role, 'level', p.level, 'class_name', p.class_name, 'school', s.name, 'note', w.note, 'contact', w.contact, 'match', w.guess_match,
      'at', w.created_at, 'has_recovery', exists (select 1 from public.recovery_codes rc where rc.user_id = p.id),
      'classes', (select string_agg(c.name, ', ') from public.class_members m join public.classes c on c.id = m.class_id where m.student_id = p.id and c.teacher_id = auth.uid()))
    order by w.created_at), '[]'::jsonb)
  from public.password_requests w join public.profiles p on p.id = w.user_id left join public.schools s on s.id = p.school_id
  where w.status = 'open' and public.can_reset(w.user_id)
$$;

-- owner and admins: every request, answered or not, and who answered
create or replace function public.pw_requests_log() returns jsonb
language plpgsql stable security definer set search_path = public as $$
begin
  if not public.is_staff() then raise exception 'Not allowed'; end if;
  return coalesce((select jsonb_agg(jsonb_build_object('id', w.id, 'display_name', p.display_name, 'username', p.username, 'role', p.role, 'school', s.name,
      'match', w.guess_match, 'note', w.note, 'status', w.status, 'at', w.created_at, 'handled_at', w.handled_at,
      'handled_by', (select username from public.profiles x where x.id = w.handled_by)) order by w.created_at desc)
    from (select * from public.password_requests order by created_at desc limit 200) w join public.profiles p on p.id = w.user_id
    left join public.schools s on s.id = p.school_id), '[]'::jsonb);
end $$;

-- a temporary password (8 digits) for someone who asked; valid for a few minutes, then they must choose their own
create or replace function public.give_temp_password(p_user uuid) returns jsonb
language plpgsql security definer set search_path = public, auth as $$
declare pw text; mins int := greatest(public.setting_int('temp_password_minutes', 10), 1); t public.profiles; until timestamptz;
begin
  if not public.can_reset(p_user) then raise exception 'Not allowed'; end if;
  select * into t from public.profiles where id = p_user;
  select string_agg(substr('0123456789', 1 + (get_byte(x.b, i) % 10), 1), '' order by i) into pw
    from (select extensions.gen_random_bytes(8) b) x, generate_series(0, 7) i;
  until := now() + make_interval(mins => mins);
  update auth.users set encrypted_password = extensions.crypt(pw, extensions.gen_salt('bf')), updated_at = now() where id = p_user;
  update public.profiles set must_change_pw = true, temp_pw_until = until where id = p_user;
  update public.password_requests set status = 'done', handled_by = auth.uid(), handled_at = now() where user_id = p_user and status = 'open';
  if to_regclass('auth.sessions') is not null then execute 'delete from auth.sessions where user_id = $1' using p_user; end if;
  return jsonb_build_object('password', pw, 'until', until, 'minutes', mins, 'username', t.username, 'display_name', t.display_name);
end $$;

-- the signed-in person chooses a new password (after a temporary one, which must not have run out)
create or replace function public.set_my_password(p_password text) returns void
language plpgsql security definer set search_path = public, auth as $$
declare p public.profiles;
begin
  select * into p from public.profiles where id = auth.uid() and status = 'active';
  if p.id is null then raise exception 'Not signed in'; end if;
  if p.must_change_pw and p.temp_pw_until < now() then raise exception 'Your temporary password has run out. Please ask for a new one.'; end if;
  if length(coalesce(p_password, '')) < 6 then raise exception 'The password needs at least 6 characters.'; end if;
  update auth.users set encrypted_password = extensions.crypt(p_password, extensions.gen_salt('bf')), updated_at = now() where id = p.id;
  update public.profiles set must_change_pw = false, temp_pw_until = null where id = p.id;
end $$;

-- close password requests without a reset (e.g. a request nobody recognises)
create or replace function public.admin_pw_requests_done(p_users uuid[]) returns int
language plpgsql security definer set search_path = public as $$
declare n int := 0; u uuid;
begin
  foreach u in array coalesce(p_users, '{}') loop
    if public.can_reset(u) then
      update public.password_requests set status = 'rejected', handled_by = auth.uid(), handled_at = now() where user_id = u and status = 'open';
      n := n + 1;
    end if;
  end loop;
  return n;
end $$;

-- ---------------------------------------------------------------------
-- Password recovery without e-mail: a recovery code, or a request to the owner / school
-- ---------------------------------------------------------------------
-- a new recovery code for the caller (the old one stops working); shown once, only its hash is kept
create or replace function public.make_recovery_code() returns text
language plpgsql security definer set search_path = public as $$
declare c text;
begin
  if public.my_role() is null then raise exception 'Not signed in'; end if;
  c := 'R-' || public.random_token(4) || '-' || public.random_token(4) || '-' || public.random_token(4) || '-' || public.random_token(4);
  insert into public.recovery_codes (user_id, code_hash) values (auth.uid(), public.code_hash(c))
    on conflict (user_id) do update set code_hash = excluded.code_hash, created_at = now();
  return c;
end $$;

-- forgotten password: username + recovery code + new password. Answers 'ok', 'wrong', 'wait' or 'short' (no error, so that failed tries are kept)
create or replace function public.reset_password_with_code(p_username text, p_code text, p_password text) returns text
language plpgsql security definer set search_path = public, auth as $$
declare un text := lower(trim(coalesce(p_username, ''))); u public.profiles; h text; fails int;
begin
  if length(coalesce(p_password, '')) < 6 then return 'short'; end if;
  select count(*) into fails from public.recovery_attempts where username = un and not ok and at > now() - interval '1 hour';
  if fails >= 5 then return 'wait'; end if;
  select * into u from public.profiles where username = un;
  if u.id is not null then select code_hash into h from public.recovery_codes where user_id = u.id; end if;
  if u.id is null or h is null or h <> public.code_hash(p_code) then
    insert into public.recovery_attempts (username, ok) values (un, false);
    return 'wrong';
  end if;
  update auth.users set encrypted_password = extensions.crypt(p_password, extensions.gen_salt('bf')), updated_at = now() where id = u.id;
  delete from public.recovery_codes where user_id = u.id;   -- a code works once
  update public.profiles set must_change_pw = false, temp_pw_until = null where id = u.id;
  insert into public.recovery_attempts (username, ok) values (un, true);
  update public.password_requests set status = 'done', handled_at = now() where user_id = u.id and status = 'open';
  if to_regclass('auth.sessions') is not null then execute 'delete from auth.sessions where user_id = $1' using u.id; end if;
  return 'ok';
end $$;

-- "I forgot my password": username + a password the person remembers (checked, never kept) + a note.
-- Goes to their teacher, school admin and the owner. Never says whether the username exists.
create or replace function public.request_password_reset(p_username text, p_guess text, p_note text, p_contact text default null) returns void
language plpgsql security definer set search_path = public as $$
declare u public.profiles; n int; m text;
begin
  select * into u from public.profiles where username = lower(trim(coalesce(p_username, '')));
  if u.id is null then return; end if;
  select count(*) into n from public.password_requests where user_id = u.id and created_at > now() - interval '1 day';
  if n >= 3 then return; end if;
  m := public.password_guess(u.id, p_guess);
  if exists (select 1 from public.password_requests where user_id = u.id and status = 'open') then
    update public.password_requests set contact = left(p_contact, 80), note = left(p_note, 200), guess_match = m, created_at = now() where user_id = u.id and status = 'open';
  else
    insert into public.password_requests (user_id, contact, note, guess_match) values (u.id, left(p_contact, 80), left(p_note, 200), m);
  end if;
end $$;

create or replace function public.admin_delete_users(p_users uuid[]) returns int
language plpgsql security definer set search_path = public, auth as $$
declare n int := 0; u uuid;
begin
  if public.my_role() <> 'owner' then raise exception 'Only the owner can delete accounts.'; end if;
  foreach u in array p_users loop
    if public.can_manage(u) then delete from auth.users where id = u; n := n + 1; end if;
  end loop;
  return n;
end $$;

-- ---------------------------------------------------------------------
-- School admin
-- ---------------------------------------------------------------------
create or replace function public.school_people() returns jsonb
language plpgsql stable security definer set search_path = public as $$
declare sid uuid; ids uuid[];
begin
  if public.my_role() <> 'school_admin' then raise exception 'Not allowed'; end if;
  select school_id into sid from public.profiles where id = auth.uid();
  select array_agg(id) into ids from public.profiles where school_id = sid and role in ('student', 'teacher');
  return public.people_rows(coalesce(ids, '{}'));
end $$;

-- approve / reject members and give or take seats (seats limited by the school's licence)
create or replace function public.school_set_members(p_users uuid[], p_status text, p_seat boolean) returns int
language plpgsql security definer set search_path = public as $$
declare me public.profiles; s public.schools; n int := 0; u uuid; used int;
begin
  select * into me from public.profiles where id = auth.uid() and status = 'active' and role = 'school_admin';
  if me.id is null then raise exception 'Not allowed'; end if;
  select * into s from public.schools where id = me.school_id;
  foreach u in array p_users loop
    if not public.can_manage(u) then continue; end if;
    if p_status is not null then update public.profiles set school_status = p_status, seat = case when p_status = 'approved' then seat else false end where id = u; end if;
    if p_seat is not null then
      if p_seat then
        select count(*) into used from public.profiles where school_id = s.id and seat and role in ('student', 'teacher');
        if used >= s.seats then raise exception 'No free seats left (% of % used). Enter a school code with more seats.', used, s.seats; end if;
        update public.profiles set seat = true, school_status = 'approved' where id = u and not seat;
      else
        update public.profiles set seat = false where id = u;
      end if;
    end if;
    n := n + 1;
  end loop;
  return n;
end $$;

-- ---------------------------------------------------------------------
-- Teacher
-- ---------------------------------------------------------------------
create or replace function public.teacher_classes() returns jsonb
language sql stable security definer set search_path = public as $$
  select coalesce(jsonb_agg(jsonb_build_object('id', c.id, 'name', c.name, 'join_code', c.join_code, 'created_at', c.created_at,
           'students', (select count(*) from public.class_members m where m.class_id = c.id),
           'assignments', (select count(*) from public.assignments a where a.class_id = c.id)) order by c.created_at), '[]'::jsonb)
  from public.classes c where c.teacher_id = auth.uid()
$$;

create or replace function public.class_people(p_class uuid) returns jsonb
language plpgsql stable security definer set search_path = public as $$
declare ids uuid[];
begin
  if not exists (select 1 from public.classes where id = p_class and (teacher_id = auth.uid() or public.is_staff())) then raise exception 'Not allowed'; end if;
  select array_agg(student_id) into ids from public.class_members where class_id = p_class;
  return public.people_rows(coalesce(ids, '{}'));
end $$;

-- ---------------------------------------------------------------------
-- Function permissions
-- ---------------------------------------------------------------------
revoke execute on all functions in schema public from public, anon;
grant execute on all functions in schema public to authenticated;
-- internal building blocks: only the app's own functions may call them
revoke execute on function public.user_stats(uuid[]) from authenticated;
revoke execute on function public.people_rows(uuid[]) from authenticated;
revoke execute on function public.handle_new_user() from authenticated;
revoke execute on function public.qstate(uuid[], text[]) from authenticated;
revoke execute on function public.progress_json(uuid, text[]) from authenticated;
revoke execute on function public.subject_until(uuid, text) from authenticated;
revoke execute on function public.subs_of(uuid) from authenticated;
revoke execute on function public.full_subjects(uuid) from authenticated;
revoke execute on function public.full_until_of(uuid) from authenticated;
revoke execute on function public.access_of(uuid) from authenticated;
revoke execute on function public.assigned_qids(uuid) from authenticated;
revoke execute on function public.can_see_question(uuid, text) from authenticated;
revoke execute on function public.report_subjects(uuid) from authenticated;
revoke execute on function public.class_assignments_json(uuid) from authenticated;
revoke execute on function public.answer_ok(public.questions, text, boolean) from authenticated;
grant execute on function public.list_schools() to anon, authenticated;
grant execute on function public.username_available(text) to anon, authenticated;
grant execute on function public.reset_password_with_code(text, text, text) to anon, authenticated;
grant execute on function public.request_password_reset(text, text, text, text) to anon, authenticated;
revoke execute on function public.password_guess(uuid, text) from authenticated;
revoke execute on function public.record_password_change() from authenticated;
