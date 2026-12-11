-- =====================================================================
-- UMUTCAN self-study LMS: tables and functions
-- It runs beside Olympiad Challenge in the same Supabase project and
-- uses the same accounts (profiles) and classes.
--
-- Run in Supabase: Dashboard → SQL Editor → New query → paste → Run.
-- Run it after 01-schema.sql. It is safe to re-run, and it does not
-- change any Olympiad Challenge table, function or rule.
--
-- The tables live in their own schema (lms), which the website cannot
-- reach directly. The site works only through the public.lms_* functions
-- below, and every function checks who is asking.
--   student : their own work
--   mentor  : (Olympiad Challenge teacher) students in their classes
--   admin   : owner and admins see everything
-- =====================================================================

create schema if not exists lms;
revoke all on schema lms from public;

-- drop the old copies of the functions first, so that a changed signature never leaves an old copy behind
do $$ declare r record; begin
  for r in select p.oid::regprocedure sig from pg_proc p join pg_namespace n on n.oid = p.pronamespace
           where n.nspname = 'public' and p.proname like 'lms\_%'
  loop execute 'drop function if exists ' || r.sig || ' cascade'; end loop;
end $$;

-- ---------------------------------------------------------------------
-- Tables
-- ---------------------------------------------------------------------
-- books (PDF in storage) and videos or playlists (YouTube) whose use is tracked
create table if not exists lms.media (
  id         uuid primary key default gen_random_uuid(),
  kind       text not null check (kind in ('book', 'video', 'playlist')),
  title      text not null,
  url        text not null,                   -- book: path in the lms-books bucket; video/playlist: YouTube link
  meta       jsonb not null default '{}'::jsonb,
  created_by uuid references public.profiles (id) on delete set null,
  created_at timestamptz not null default now()
);

-- assignments: exam, video, reading, practice, other
create table if not exists lms.tasks (
  id          uuid primary key default gen_random_uuid(),
  type        text not null check (type in ('exam', 'video', 'reading', 'practice', 'other')),
  title       text not null,
  subject     text,
  link        text,
  notes       text,
  class_id    uuid references public.classes (id) on delete cascade,
  student_ids uuid[] not null default '{}',  -- when not empty: only these students, instead of the class
  media_id    uuid references lms.media (id) on delete set null,
  due         date,
  mins        int,
  opts        int not null default 4,
  reveal      boolean not null default true,
  key         jsonb not null default '[]'::jsonb,   -- exam: [{a: answer, t: topic, m: marks, q: question, o: [options]}]
  created_by  uuid not null references public.profiles (id) on delete cascade,
  created_at  timestamptz not null default now(),
  updated_at  timestamptz not null default now()
);
create index if not exists lms_tasks_class on lms.tasks (class_id);

-- exam answers, marked by the server
create table if not exists lms.attempts (
  id      uuid primary key default gen_random_uuid(),
  task_id uuid not null references lms.tasks (id) on delete cascade,
  user_id uuid not null references public.profiles (id) on delete cascade,
  ans     jsonb not null default '[]'::jsonb,
  ok      jsonb not null default '[]'::jsonb,
  got     numeric not null default 0,
  tot     numeric not null default 0,
  secs    int,
  at      timestamptz not null default now()
);
create index if not exists lms_attempts_user on lms.attempts (user_id, task_id, at);

-- study sessions the student logs (for an assignment or self-study)
create table if not exists lms.logs (
  id      uuid primary key default gen_random_uuid(),
  user_id uuid not null references public.profiles (id) on delete cascade,
  task_id uuid references lms.tasks (id) on delete set null,
  type    text not null check (type in ('video', 'reading', 'practice', 'other')),
  title   text,
  mins    int not null default 0,
  pages   int not null default 0,
  status  text not null default 'done' check (status in ('done', 'doing')),
  rating  int not null default 0 check (rating between 0 and 5),
  note    text,
  at      timestamptz not null default now()
);
create index if not exists lms_logs_user on lms.logs (user_id, at);

-- mentor notes to a student
create table if not exists lms.notes (
  id         uuid primary key default gen_random_uuid(),
  student_id uuid not null references public.profiles (id) on delete cascade,
  by_id      uuid references public.profiles (id) on delete set null,
  task_id    uuid references lms.tasks (id) on delete set null,
  text       text not null,
  at         timestamptz not null default now(),
  read_at    timestamptz
);
create index if not exists lms_notes_student on lms.notes (student_id, at);

-- "I studied this" ticks on missing topics
create table if not exists lms.studied (
  user_id uuid not null references public.profiles (id) on delete cascade,
  topic   text not null,
  at      timestamptz not null default now(),
  primary key (user_id, topic)
);

-- a study link for each exam topic
create table if not exists lms.resources (
  topic      text primary key,
  url        text not null,
  updated_by uuid references public.profiles (id) on delete set null,
  updated_at timestamptz not null default now()
);

-- tracking: one row per person, book or video, item (page number or video id) and day
create table if not exists lms.activity (
  user_id  uuid not null references public.profiles (id) on delete cascade,
  media_id uuid not null references lms.media (id) on delete cascade,
  item     text not null,
  day      date not null default current_date,
  title    text,
  secs     int not null default 0,
  opens    int not null default 0,
  maxpos   numeric,                -- video: furthest second reached
  dur      numeric,                -- video: length in seconds
  first_at timestamptz not null default now(),
  last_at  timestamptz not null default now(),
  primary key (user_id, media_id, item, day)
);

-- ---------------------------------------------------------------------
-- Helpers
-- ---------------------------------------------------------------------
create or replace function public.lms_role() returns text
language sql stable security definer set search_path = public as $$
  select case when public.my_role() in ('owner', 'admin') then 'admin'
              when public.my_role() in ('teacher', 'school_admin') then 'mentor'
              when public.my_role() = 'student' then 'student' end
$$;

-- may the person signed in see this user's work?
create or replace function public.lms_sees(uid uuid) returns boolean
language sql stable security definer set search_path = public as $$
  select public.lms_role() is not null and (uid = auth.uid() or public.is_staff() or public.teaches_student(uid))
$$;

-- is this assignment for this student?
create or replace function public.lms_targets(t_class uuid, t_students uuid[], uid uuid) returns boolean
language sql stable security definer set search_path = public as $$
  select case when cardinality(t_students) > 0 then uid = any (t_students)
              when t_class is not null then exists (select 1 from public.class_members m where m.class_id = t_class and m.student_id = uid)
              else false end
$$;

-- may the person signed in see this assignment?
create or replace function public.lms_task_visible(t lms.tasks) returns boolean
language sql stable security definer set search_path = public as $$
  select public.is_staff() or t.created_by = auth.uid()
      or (t.class_id is not null and public.teaches_class(t.class_id))
      or exists (select 1 from unnest(t.student_ids) s where public.teaches_student(s))
      or public.lms_targets(t.class_id, t.student_ids, auth.uid())
$$;

-- is an answer right? letters and words exactly (ignoring case and spaces), numbers within 0.5%
create or replace function public.lms_right(k text, a text) returns boolean
language sql immutable set search_path = public as $$
  select case
    when coalesce(trim(a), '') = '' then false
    when trim(k) ~ '^[-+]?([0-9]+\.?[0-9]*|\.[0-9]+)$' and trim(a) ~ '^[-+]?([0-9]+\.?[0-9]*|\.[0-9]+)$'
      then abs(trim(a)::numeric - trim(k)::numeric) <= greatest(0.000000001, abs(trim(k)::numeric) * 0.005)
    else lower(regexp_replace(k, '\s', '', 'g')) = lower(regexp_replace(a, '\s', '', 'g'))
  end
$$;

-- the answer key as a student may see it: answers only after an attempt, and only when the exam reveals them
create or replace function public.lms_key_for(t lms.tasks, uid uuid, staff boolean) returns jsonb
language sql stable security definer set search_path = public as $$
  select coalesce(jsonb_agg(
           jsonb_strip_nulls(jsonb_build_object(
             't', e.v ->> 't', 'm', coalesce((e.v ->> 'm')::numeric, 1), 'q', e.v ->> 'q', 'o', e.v -> 'o',
             'k', case when (e.v ->> 'a') ~ '^[A-E]$' then 'mc' else 'text' end,
             'a', case when staff or (t.reveal and exists (select 1 from lms.attempts x where x.task_id = t.id and x.user_id = uid))
                       then e.v ->> 'a' end))
           order by e.i), '[]'::jsonb)
  from jsonb_array_elements(t.key) with ordinality e(v, i)
$$;

-- ---------------------------------------------------------------------
-- Everything the page needs after sign-in, in one call
-- ---------------------------------------------------------------------
create or replace function public.lms_bootstrap() returns jsonb
language plpgsql volatile security definer set search_path = public as $$
declare me public.profiles; r text := public.lms_role(); staff boolean; ids uuid[]; tids uuid[];
begin
  select * into me from public.profiles where id = auth.uid();
  if me.id is null then return null; end if;
  if r is null then return jsonb_build_object('me', jsonb_build_object('id', me.id, 'name', me.display_name, 'blocked', true)); end if;
  staff := r in ('admin', 'mentor');
  update public.profiles set last_seen = now() where id = me.id;

  -- people whose work this person may see
  select array_agg(p.id) into ids from public.profiles p
  where p.id = me.id
     or (p.role = 'student' and r = 'admin' and (exists (select 1 from public.class_members m where m.student_id = p.id)
                                              or exists (select 1 from lms.attempts a where a.user_id = p.id)
                                              or exists (select 1 from lms.logs l where l.user_id = p.id)))
     or (p.role = 'student' and r = 'mentor' and public.teaches_student(p.id));

  select array_agg(t.id) into tids from lms.tasks t where public.lms_task_visible(t);

  return jsonb_build_object(
    'me', jsonb_build_object('id', me.id, 'name', me.display_name, 'user', me.username, 'role', r, 'ref', me.ref),
    'users', (select coalesce(jsonb_agg(jsonb_build_object(
                'id', p.id, 'name', p.display_name, 'user', p.username,
                'role', case when p.role in ('owner', 'admin') then 'admin' when p.role in ('teacher', 'school_admin') then 'mentor' else 'student' end,
                'classes', (select coalesce(jsonb_agg(m.class_id), '[]'::jsonb) from public.class_members m where m.student_id = p.id),
                'last_seen', p.last_seen)), '[]'::jsonb)
              from public.profiles p where p.id = any (ids)),
    -- names of everyone the page mentions (mentors, authors of notes and assignments)
    'names', (select coalesce(jsonb_object_agg(p.id, p.display_name), '{}'::jsonb) from public.profiles p
              where p.id = any (ids)
                 or p.id in (select c.teacher_id from public.classes c join public.class_members m on m.class_id = c.id where m.student_id = any (ids))
                 or p.id in (select n.by_id from lms.notes n where n.student_id = any (ids))
                 or p.id in (select t.created_by from lms.tasks t where t.id = any (tids))),
    'classes', (select coalesce(jsonb_agg(jsonb_build_object('id', c.id, 'name', c.name, 'teacher', c.teacher_id,
                  'code', case when c.teacher_id = me.id or r = 'admin' then c.join_code end) order by c.name), '[]'::jsonb)
                from public.classes c
                where c.teacher_id = me.id or (r = 'admin')
                   or exists (select 1 from public.class_members m where m.class_id = c.id and m.student_id = me.id)),
    'tasks', (select coalesce(jsonb_agg(jsonb_build_object(
                'id', t.id, 'type', t.type, 'title', t.title, 'subject', t.subject, 'link', t.link, 'notes', t.notes,
                'class_id', t.class_id, 'to', to_jsonb(t.student_ids), 'media', t.media_id, 'due', t.due, 'mins', t.mins,
                'opts', t.opts, 'reveal', t.reveal, 'by', t.created_by, 'at', t.created_at,
                'key', public.lms_key_for(t, me.id, staff)) order by t.due nulls last, t.created_at), '[]'::jsonb)
              from lms.tasks t where t.id = any (tids)),
    'attempts', (select coalesce(jsonb_agg(jsonb_build_object('id', a.id, 'task', a.task_id, 'user', a.user_id, 'ans', a.ans, 'ok', a.ok,
                   'got', a.got, 'tot', a.tot, 'secs', a.secs, 'at', a.at) order by a.at), '[]'::jsonb)
                 from lms.attempts a where a.user_id = any (ids) and a.task_id = any (tids)),
    'logs', (select coalesce(jsonb_agg(jsonb_build_object('id', l.id, 'task', l.task_id, 'user', l.user_id, 'type', l.type, 'title', l.title,
               'mins', l.mins, 'pages', l.pages, 'status', l.status, 'rating', l.rating, 'note', l.note, 'at', l.at) order by l.at), '[]'::jsonb)
             from lms.logs l where l.user_id = any (ids)),
    'notes', (select coalesce(jsonb_agg(jsonb_build_object('id', n.id, 'user', n.student_id, 'by', n.by_id, 'task', n.task_id,
                'text', n.text, 'at', n.at, 'read', n.read_at is not null) order by n.at), '[]'::jsonb)
              from lms.notes n where n.student_id = any (ids)),
    'studied', (select coalesce(jsonb_agg(jsonb_build_object('user', s.user_id, 'topic', s.topic, 'at', s.at)), '[]'::jsonb)
                from lms.studied s where s.user_id = any (ids)),
    -- tracked reading and viewing time per person, book or video and day (last 30 days)
    'track', (select coalesce(jsonb_agg(jsonb_build_object('user', z.user_id, 'media', z.media_id, 'day', z.day, 'secs', z.s, 'items', z.n)), '[]'::jsonb)
              from (select user_id, media_id, day, sum(secs)::int s, count(*)::int n from lms.activity
                    where user_id = any (ids) and day > current_date - 30 group by 1, 2, 3) z),
    'res', (select coalesce(jsonb_object_agg(topic, url), '{}'::jsonb) from lms.resources),
    'media', (select coalesce(jsonb_agg(jsonb_build_object('id', m.id, 'kind', m.kind, 'title', m.title, 'url', m.url, 'meta', m.meta,
                'by', m.created_by, 'at', m.created_at) order by m.created_at), '[]'::jsonb) from lms.media m)
  );
end $$;

-- ---------------------------------------------------------------------
-- Mentors and admins: assignments, notes, study links, books and videos
-- ---------------------------------------------------------------------
create or replace function public.lms_save_task(p jsonb) returns uuid
language plpgsql security definer set search_path = public as $$
declare r text := public.lms_role(); tid uuid := nullif(p ->> 'id', '')::uuid; old lms.tasks;
        cid uuid := nullif(p ->> 'class_id', '')::uuid; sids uuid[]; ty text := p ->> 'type'; lk text := trim(coalesce(p ->> 'link', ''));
begin
  if r not in ('admin', 'mentor') then raise exception 'Only mentors can set assignments.'; end if;
  if ty not in ('exam', 'video', 'reading', 'practice', 'other') then raise exception 'Unknown assignment type.'; end if;
  if trim(coalesce(p ->> 'title', '')) = '' then raise exception 'The assignment needs a title.'; end if;
  if lk <> '' and lk !~ '^https://' then raise exception 'The link must start with https://'; end if;
  sids := array(select x::uuid from jsonb_array_elements_text(coalesce(p -> 'to', '[]'::jsonb)) x);
  if cid is null and cardinality(sids) = 0 then raise exception 'Choose a class or at least one student.'; end if;
  if r <> 'admin' and cid is not null and not public.teaches_class(cid) then raise exception 'You can only assign work to your own classes.'; end if;
  if r <> 'admin' and exists (select 1 from unnest(sids) s where not public.teaches_student(s)) then raise exception 'You can only assign work to your own students.'; end if;
  if ty = 'exam' and jsonb_array_length(coalesce(p -> 'key', '[]'::jsonb)) = 0 then raise exception 'An exam needs an answer key.'; end if;
  if tid is not null then
    select * into old from lms.tasks where id = tid;
    if old.id is null then raise exception 'Assignment not found.'; end if;
    if r <> 'admin' and old.created_by <> auth.uid() then raise exception 'You can only change your own assignments.'; end if;
    update lms.tasks set type = ty, title = trim(p ->> 'title'), subject = nullif(trim(coalesce(p ->> 'subject', '')), ''),
      link = nullif(lk, ''), notes = nullif(trim(coalesce(p ->> 'notes', '')), ''), class_id = cid, student_ids = sids,
      media_id = nullif(p ->> 'media', '')::uuid, due = nullif(p ->> 'due', '')::date, mins = nullif(p ->> 'mins', '')::int,
      opts = case when (p ->> 'opts') = '5' then 5 else 4 end, reveal = coalesce((p ->> 'reveal')::boolean, true),
      key = case when ty = 'exam' then coalesce(p -> 'key', '[]'::jsonb) else '[]'::jsonb end, updated_at = now()
    where id = tid;
  else
    insert into lms.tasks (type, title, subject, link, notes, class_id, student_ids, media_id, due, mins, opts, reveal, key, created_by)
    values (ty, trim(p ->> 'title'), nullif(trim(coalesce(p ->> 'subject', '')), ''), nullif(lk, ''), nullif(trim(coalesce(p ->> 'notes', '')), ''),
            cid, sids, nullif(p ->> 'media', '')::uuid, nullif(p ->> 'due', '')::date, nullif(p ->> 'mins', '')::int,
            case when (p ->> 'opts') = '5' then 5 else 4 end, coalesce((p ->> 'reveal')::boolean, true),
            case when ty = 'exam' then coalesce(p -> 'key', '[]'::jsonb) else '[]'::jsonb end, auth.uid())
    returning id into tid;
  end if;
  return tid;
end $$;

create or replace function public.lms_delete_task(p_id uuid) returns void
language plpgsql security definer set search_path = public as $$
declare t lms.tasks;
begin
  select * into t from lms.tasks where id = p_id;
  if t.id is null then return; end if;
  if not (public.is_staff() or t.created_by = auth.uid()) then raise exception 'You can only delete your own assignments.'; end if;
  delete from lms.tasks where id = p_id;
end $$;

create or replace function public.lms_send_note(p_student uuid, p_text text, p_task uuid default null) returns uuid
language plpgsql security definer set search_path = public as $$
declare nid uuid;
begin
  if public.lms_role() not in ('admin', 'mentor') then raise exception 'Only mentors can send notes.'; end if;
  if not (public.is_staff() or public.teaches_student(p_student)) then raise exception 'This student is not in your classes.'; end if;
  if trim(coalesce(p_text, '')) = '' then raise exception 'The note is empty.'; end if;
  insert into lms.notes (student_id, by_id, task_id, text) values (p_student, auth.uid(), p_task, left(trim(p_text), 4000)) returning id into nid;
  return nid;
end $$;

create or replace function public.lms_save_resources(p jsonb) returns int
language plpgsql security definer set search_path = public as $$
declare k text; v text; n int := 0;
begin
  if public.lms_role() not in ('admin', 'mentor') then raise exception 'Only mentors can change study links.'; end if;
  for k, v in select key, value #>> '{}' from jsonb_each(coalesce(p, '{}'::jsonb)) loop
    if trim(coalesce(v, '')) = '' then delete from lms.resources where topic = k;
    elsif trim(v) ~ '^https://' then
      insert into lms.resources (topic, url, updated_by) values (k, trim(v), auth.uid())
      on conflict (topic) do update set url = excluded.url, updated_by = excluded.updated_by, updated_at = now();
      n := n + 1;
    end if;
  end loop;
  return n;
end $$;

create or replace function public.lms_save_media(p jsonb) returns uuid
language plpgsql security definer set search_path = public as $$
declare mid uuid := nullif(p ->> 'id', '')::uuid; k text := p ->> 'kind'; old lms.media;
begin
  if public.lms_role() not in ('admin', 'mentor') then raise exception 'Only mentors can add books and videos.'; end if;
  if k not in ('book', 'video', 'playlist') then raise exception 'Unknown kind.'; end if;
  if trim(coalesce(p ->> 'title', '')) = '' or trim(coalesce(p ->> 'url', '')) = '' then raise exception 'Give a title and a file or link.'; end if;
  if mid is not null then
    select * into old from lms.media where id = mid;
    if old.id is null then raise exception 'Not found.'; end if;
    if not (public.is_staff() or old.created_by = auth.uid()) then raise exception 'You can only change what you added.'; end if;
    update lms.media set kind = k, title = trim(p ->> 'title'), url = trim(p ->> 'url'), meta = coalesce(p -> 'meta', '{}'::jsonb) where id = mid;
  else
    insert into lms.media (kind, title, url, meta, created_by) values (k, trim(p ->> 'title'), trim(p ->> 'url'), coalesce(p -> 'meta', '{}'::jsonb), auth.uid())
    returning id into mid;
  end if;
  return mid;
end $$;

create or replace function public.lms_delete_media(p_id uuid) returns void
language plpgsql security definer set search_path = public as $$
declare m lms.media;
begin
  select * into m from lms.media where id = p_id;
  if m.id is null then return; end if;
  if not (public.is_staff() or m.created_by = auth.uid()) then raise exception 'You can only remove what you added.'; end if;
  delete from lms.media where id = p_id;
end $$;

-- ---------------------------------------------------------------------
-- Students: exams, study log, notes, topics, tracking
-- ---------------------------------------------------------------------
create or replace function public.lms_submit(p_task uuid, p_ans jsonb, p_secs int) returns jsonb
language plpgsql security definer set search_path = public as $$
declare t lms.tasks; e record; a text; good boolean; m numeric; ok jsonb := '[]'::jsonb; got numeric := 0; tot numeric := 0; x lms.attempts;
begin
  if public.lms_role() is null then raise exception 'Not signed in.'; end if;
  select * into t from lms.tasks where id = p_task;
  if t.id is null or t.type <> 'exam' then raise exception 'Exam not found.'; end if;
  if not public.lms_targets(t.class_id, t.student_ids, auth.uid()) then raise exception 'This exam is not assigned to you.'; end if;
  for e in select v, (i - 1)::int as n from jsonb_array_elements(t.key) with ordinality q(v, i) loop
    a := coalesce(p_ans ->> e.n, '');
    good := public.lms_right(e.v ->> 'a', a);
    m := coalesce((e.v ->> 'm')::numeric, 1);
    ok := ok || to_jsonb(good); tot := tot + m; if good then got := got + m; end if;
  end loop;
  insert into lms.attempts (task_id, user_id, ans, ok, got, tot, secs)
  values (t.id, auth.uid(), coalesce(p_ans, '[]'::jsonb), ok, got, tot, least(greatest(coalesce(p_secs, 0), 0), 86400))
  returning * into x;
  return jsonb_build_object('id', x.id, 'task', x.task_id, 'user', x.user_id, 'ans', x.ans, 'ok', x.ok, 'got', x.got, 'tot', x.tot, 'secs', x.secs, 'at', x.at,
                            'key', public.lms_key_for(t, auth.uid(), false));
end $$;

create or replace function public.lms_log(p jsonb) returns uuid
language plpgsql security definer set search_path = public as $$
declare tid uuid := nullif(p ->> 'task', '')::uuid; t lms.tasks; lid uuid; ty text := p ->> 'type';
begin
  if public.lms_role() is null then raise exception 'Not signed in.'; end if;
  if tid is not null then
    select * into t from lms.tasks where id = tid;
    if t.id is null or not public.lms_targets(t.class_id, t.student_ids, auth.uid()) then raise exception 'This assignment is not yours.'; end if;
    ty := case when t.type = 'exam' then 'other' else t.type end;
  end if;
  if ty not in ('video', 'reading', 'practice', 'other') then ty := 'other'; end if;
  insert into lms.logs (user_id, task_id, type, title, mins, pages, status, rating, note)
  values (auth.uid(), tid, ty, left(nullif(trim(coalesce(p ->> 'title', '')), ''), 300),
          least(greatest(coalesce((p ->> 'mins')::int, 0), 0), 600), least(greatest(coalesce((p ->> 'pages')::int, 0), 0), 2000),
          case when p ->> 'status' = 'doing' then 'doing' else 'done' end, least(greatest(coalesce((p ->> 'rating')::int, 0), 0), 5),
          left(nullif(trim(coalesce(p ->> 'note', '')), ''), 2000))
  returning id into lid;
  return lid;
end $$;

create or replace function public.lms_notes_read() returns int
language sql security definer set search_path = public as $$
  with u as (update lms.notes set read_at = now() where student_id = auth.uid() and read_at is null returning 1) select count(*)::int from u
$$;

create or replace function public.lms_set_studied(p_topic text, p_on boolean) returns void
language plpgsql security definer set search_path = public as $$
begin
  if public.lms_role() is null then raise exception 'Not signed in.'; end if;
  if p_on then insert into lms.studied (user_id, topic) values (auth.uid(), left(p_topic, 200)) on conflict (user_id, topic) do update set at = now();
  else delete from lms.studied where user_id = auth.uid() and topic = p_topic; end if;
end $$;

-- called by the book reader and the video player every few seconds while in use
create or replace function public.lms_track(p_media uuid, p_item text, p_title text, p_secs int, p_open boolean, p_pos numeric default null, p_dur numeric default null)
returns void language plpgsql security definer set search_path = public as $$
begin
  if public.lms_role() is null or not exists (select 1 from lms.media where id = p_media) then return; end if;
  insert into lms.activity (user_id, media_id, item, title, secs, opens, maxpos, dur)
  values (auth.uid(), p_media, left(coalesce(p_item, '?'), 100), left(p_title, 300), least(greatest(coalesce(p_secs, 0), 0), 120),
          case when p_open then 1 else 0 end, p_pos, p_dur)
  on conflict (user_id, media_id, item, day) do update set
    secs   = lms.activity.secs + excluded.secs,
    opens  = lms.activity.opens + excluded.opens,
    maxpos = greatest(coalesce(lms.activity.maxpos, 0), coalesce(excluded.maxpos, 0)),
    dur    = coalesce(excluded.dur, lms.activity.dur),
    title  = coalesce(nullif(excluded.title, ''), lms.activity.title),
    last_at = now();
end $$;

-- what a student opened, read and watched, and their use of Olympiad Challenge
create or replace function public.lms_student_activity(p_user uuid) returns jsonb
language plpgsql stable security definer set search_path = public as $$
begin
  if not public.lms_sees(p_user) then raise exception 'Not allowed.'; end if;
  return jsonb_build_object(
    'media', (select coalesce(jsonb_agg(jsonb_build_object('media', z.media_id, 'item', z.item, 'title', z.title, 'secs', z.secs, 'opens', z.opens,
                'maxpos', z.maxpos, 'dur', z.dur, 'last', z.last_at, 'days', z.days) order by z.last_at desc), '[]'::jsonb)
              from (select media_id, item, max(title) title, sum(secs)::int secs, sum(opens)::int opens, max(maxpos) maxpos, max(dur) dur,
                           max(last_at) last_at, count(*)::int days
                    from lms.activity where user_id = p_user group by media_id, item) z),
    'site', jsonb_build_object(
      'last_login', (select max(at) from public.events where user_id = p_user and type = 'login'),
      'last_seen',  (select last_seen from public.profiles where id = p_user),
      'logins_30d', (select count(*) from public.events where user_id = p_user and type = 'login' and at > now() - interval '30 days'),
      'minutes_7d', (select count(*) from public.events where user_id = p_user and type = 'heartbeat' and at > now() - interval '7 days'),
      'minutes_30d', (select count(*) from public.events where user_id = p_user and type = 'heartbeat' and at > now() - interval '30 days'),
      'answers_30d', (select count(*) from public.attempts where user_id = p_user and at > now() - interval '30 days'),
      'exams_30d', (select count(*) from public.exams where user_id = p_user and at > now() - interval '30 days'),
      'days', (select coalesce(jsonb_agg(jsonb_build_object('day', d.day, 'minutes', d.minutes, 'logins', d.logins) order by d.day), '[]'::jsonb)
               from (select (at at time zone 'Africa/Lagos')::date as day, count(*) filter (where type = 'heartbeat')::int minutes,
                            count(*) filter (where type = 'login')::int logins
                     from public.events where user_id = p_user and at > now() - interval '14 days' and type in ('heartbeat', 'login')
                     group by 1) d))
  );
end $$;

-- ---------------------------------------------------------------------
-- Books: a private storage bucket; signed-in people read, mentors upload
-- ---------------------------------------------------------------------
insert into storage.buckets (id, name, public) values ('lms-books', 'lms-books', false) on conflict (id) do nothing;
drop policy if exists lms_books_read   on storage.objects;
drop policy if exists lms_books_insert on storage.objects;
drop policy if exists lms_books_delete on storage.objects;
create policy lms_books_read   on storage.objects for select to authenticated using (bucket_id = 'lms-books');
create policy lms_books_insert on storage.objects for insert to authenticated with check (bucket_id = 'lms-books' and public.lms_role() in ('admin', 'mentor'));
create policy lms_books_delete on storage.objects for delete to authenticated using (bucket_id = 'lms-books' and public.lms_role() in ('admin', 'mentor'));

-- ---------------------------------------------------------------------
-- Who may call what: signed-in users only
-- ---------------------------------------------------------------------
do $$ declare r record; begin
  for r in select p.oid::regprocedure sig from pg_proc p join pg_namespace n on n.oid = p.pronamespace
           where n.nspname = 'public' and p.proname like 'lms\_%'
  loop
    execute 'revoke all on function ' || r.sig || ' from public, anon';
    execute 'grant execute on function ' || r.sig || ' to authenticated';
  end loop;
end $$;
