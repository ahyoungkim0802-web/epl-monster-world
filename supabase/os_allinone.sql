-- =====================================================================
-- MONSTER WORLD × OS · 올인원(EPL OS) 허브 SQL — Phase 1
--
-- 실행: Supabase 대시보드 → SQL Editor → 이 파일 전체를 붙여넣고 Run
--       (여러 번 실행해도 안전합니다. 이미 적용된 schema.sql / migration_saas_v1.sql 위에 얹습니다.)
--
-- 이 파일이 만드는 것
--   ① os_state          학원당 1행 — OS 상태 전체 JSON (version 낙관적 잠금)
--   ② os_snapshot       학원별 일별 사본 (30일 보관)
--   ③ RPC               os_pull / os_push / os_version / os_snapshot_save / os_snapshot_list / os_snapshot_get
--                       — 모두 security definer · mw_need_teacher() 로 내 학원만 접근
--   ④ student_homework  (+ academy_id) — 학원 격리 RLS · 쓰기는 RPC(os_homework_upsert)만
--                       학생 포털은 토큰만으로 동작하는 get_student_homework / set_student_homework_checks
--   ⑤ storage 버킷      os-archive — Growth Archive 사진·PDF, {academy_id}/… 경로만 허용
--
-- 원칙
--   · 클라이언트가 테이블에 직접 쓰지 않는다(os_state/os_snapshot 은 select 정책만, 쓰기 정책 없음).
--   · 학원 경계는 언제나 서버가 정한다 — academy_id 는 mw_my_academy() 로만 채운다.
-- =====================================================================

-- ---------------------------------------------------------------------
-- ① OS 상태 — 학원당 1행
-- ---------------------------------------------------------------------
create table if not exists public.os_state (
  academy_id uuid primary key references public.mw_academies(id) on delete cascade,
  data       jsonb not null default '{}'::jsonb,
  version    int not null default 1,
  updated_at timestamptz not null default now(),
  updated_by uuid
);

alter table public.os_state enable row level security;

drop policy if exists os_state_read on public.os_state;
create policy os_state_read on public.os_state for select to authenticated
  using (academy_id = mw_my_academy() and mw_is_teacher());
-- insert/update/delete 정책 없음 → 클라이언트 직접 쓰기 차단 (쓰기는 os_push RPC 만)

revoke all on table public.os_state from anon;
revoke all on table public.os_state from authenticated;
grant select on table public.os_state to authenticated;

-- ---------------------------------------------------------------------
-- ② 일별 사본 — 학원별 1일 1행, 30일 보관 (os_push / os_snapshot_save 가 정리)
-- ---------------------------------------------------------------------
create table if not exists public.os_snapshot (
  academy_id uuid not null references public.mw_academies(id) on delete cascade,
  day        date not null,
  data       jsonb not null,
  version    int,
  saved_at   timestamptz not null default now(),
  primary key (academy_id, day)
);

alter table public.os_snapshot enable row level security;

drop policy if exists os_snapshot_read on public.os_snapshot;
create policy os_snapshot_read on public.os_snapshot for select to authenticated
  using (academy_id = mw_my_academy() and mw_is_teacher());

revoke all on table public.os_snapshot from anon;
revoke all on table public.os_snapshot from authenticated;
grant select on table public.os_snapshot to authenticated;

-- ---------------------------------------------------------------------
-- ③ RPC — 내 학원 OS 상태 읽기/쓰기 (security definer · mw_need_teacher)
-- ---------------------------------------------------------------------
create or replace function public.os_pull()
returns jsonb
language plpgsql stable security definer set search_path = public as $$
declare
  v_ac uuid := mw_my_academy();
  r public.os_state;
begin
  perform mw_need_teacher();
  if v_ac is null then raise exception '학원 정보를 찾을 수 없습니다.'; end if;
  select * into r from public.os_state where academy_id = v_ac;
  if not found then return null; end if;
  return jsonb_build_object(
    'academy_id', r.academy_id,
    'version',    r.version,
    'updated_at', r.updated_at,
    'updated_by', r.updated_by,
    'data',       r.data
  );
end $$;

create or replace function public.os_version()
returns int
language plpgsql stable security definer set search_path = public as $$
declare
  v_ac uuid := mw_my_academy();
  v int := 0;
begin
  perform mw_need_teacher();
  select version into v from public.os_state where academy_id = v_ac;
  return coalesce(v, 0);
end $$;

-- 낙관적 잠금: p_version 이 지금 version 과 같을 때만 올린다.
--  · p_version = 0 이고 행이 없으면 새로 만든다(version 1).
--  · 다르면 {ok:false, conflict:true, version:<현재>} 를 돌려준다 → 클라이언트가 os_pull 후 합쳐서 다시 올린다.
--  · 본문 상한 12 MB.
create or replace function public.os_push(p_data jsonb, p_version int, p_snapshot boolean default true)
returns jsonb
language plpgsql security definer set search_path = public as $$
declare
  v_ac    uuid := mw_my_academy();
  v_bytes int;
  v_new   int;
  v_now   timestamptz := now();
  v_day   date := (now() at time zone 'Asia/Seoul')::date;
begin
  perform mw_need_teacher();
  if v_ac is null then raise exception '학원 정보를 찾을 수 없습니다.'; end if;
  if p_data is null or jsonb_typeof(p_data) <> 'object' then
    raise exception 'OS 데이터 형식이 올바르지 않습니다.';
  end if;
  v_bytes := octet_length(p_data::text);
  if v_bytes > 12 * 1024 * 1024 then
    raise exception 'OS 데이터가 너무 큽니다 (% MB). 12 MB 이하로 줄여 주세요.', round(v_bytes / 1048576.0, 1);
  end if;
  if p_version is null or p_version < 0 then p_version := 0; end if;

  -- 첫 저장 (행이 아직 없을 때, p_version = 0)
  if p_version = 0 then
    insert into public.os_state(academy_id, data, version, updated_at, updated_by)
    values (v_ac, p_data, 1, v_now, auth.uid())
    on conflict (academy_id) do nothing;
    get diagnostics v_new = row_count;
    if v_new = 1 then
      if coalesce(p_snapshot, true) then
        insert into public.os_snapshot(academy_id, day, data, version, saved_at)
        values (v_ac, v_day, p_data, 1, v_now)
        on conflict (academy_id, day) do update
          set data = excluded.data, version = excluded.version, saved_at = excluded.saved_at;
        delete from public.os_snapshot where academy_id = v_ac and day < v_day - 30;
      end if;
      perform mw_log('os_push', null, jsonb_build_object('bytes', v_bytes, 'version', 1, 'created', true));
      return jsonb_build_object('ok', true, 'version', 1, 'updated_at', v_now);
    end if;
  end if;

  update public.os_state
     set data = p_data, version = version + 1, updated_at = v_now, updated_by = auth.uid()
   where academy_id = v_ac and version = p_version
  returning version into v_new;

  if v_new is null then
    select version into v_new from public.os_state where academy_id = v_ac;
    return jsonb_build_object('ok', false, 'conflict', true, 'version', coalesce(v_new, 0));
  end if;

  if coalesce(p_snapshot, true) then
    insert into public.os_snapshot(academy_id, day, data, version, saved_at)
    values (v_ac, v_day, p_data, v_new, v_now)
    on conflict (academy_id, day) do update
      set data = excluded.data, version = excluded.version, saved_at = excluded.saved_at;
    delete from public.os_snapshot where academy_id = v_ac and day < v_day - 30;
  end if;

  perform mw_log('os_push', null, jsonb_build_object('bytes', v_bytes, 'version', v_new));
  return jsonb_build_object('ok', true, 'version', v_new, 'updated_at', v_now);
end $$;

-- 지금 기기의 상태를 오늘 사본으로 한 번 더 남긴다 (사본 복구 직전 등)
create or replace function public.os_snapshot_save(p_data jsonb, p_version int default 0)
returns jsonb
language plpgsql security definer set search_path = public as $$
declare
  v_ac    uuid := mw_my_academy();
  v_day   date := (now() at time zone 'Asia/Seoul')::date;
  v_bytes int;
begin
  perform mw_need_teacher();
  if v_ac is null then raise exception '학원 정보를 찾을 수 없습니다.'; end if;
  if p_data is null or jsonb_typeof(p_data) <> 'object' then
    raise exception 'OS 데이터 형식이 올바르지 않습니다.';
  end if;
  v_bytes := octet_length(p_data::text);
  if v_bytes > 12 * 1024 * 1024 then
    raise exception 'OS 데이터가 너무 큽니다 (% MB). 12 MB 이하로 줄여 주세요.', round(v_bytes / 1048576.0, 1);
  end if;
  insert into public.os_snapshot(academy_id, day, data, version, saved_at)
  values (v_ac, v_day, p_data, coalesce(p_version, 0), now())
  on conflict (academy_id, day) do update
    set data = excluded.data, version = excluded.version, saved_at = excluded.saved_at;
  delete from public.os_snapshot where academy_id = v_ac and day < v_day - 30;
  return jsonb_build_object('ok', true, 'day', v_day);
end $$;

create or replace function public.os_snapshot_list()
returns jsonb
language plpgsql stable security definer set search_path = public as $$
declare
  v_ac uuid := mw_my_academy();
  v    jsonb;
begin
  perform mw_need_teacher();
  select coalesce(jsonb_agg(jsonb_build_object(
           'day', day, 'version', version, 'saved_at', saved_at) order by day desc), '[]'::jsonb)
    into v
    from public.os_snapshot
   where academy_id = v_ac;
  return v;
end $$;

create or replace function public.os_snapshot_get(p_day date)
returns jsonb
language plpgsql stable security definer set search_path = public as $$
declare
  v_ac uuid := mw_my_academy();
  r public.os_snapshot;
begin
  perform mw_need_teacher();
  select * into r from public.os_snapshot where academy_id = v_ac and day = p_day;
  if not found then return null; end if;
  return jsonb_build_object('day', r.day, 'version', r.version, 'saved_at', r.saved_at, 'data', r.data);
end $$;

-- ---------------------------------------------------------------------
-- ④ 학생 숙제 포털 — student_homework + academy_id (학원 격리)
-- ---------------------------------------------------------------------
-- 허브에 새로 만드는 경우와, 옛 SQL(student_homework.sql)을 먼저 돌린 프로젝트 모두 대응
create table if not exists public.student_homework (
  token          text primary key,
  student_name   text not null default '',
  class_name     text not null default '',
  homework_date  date,
  homework_items jsonb not null default '[]'::jsonb,
  checks         jsonb not null default '{}'::jsonb,
  tracks         jsonb not null default '[]'::jsonb,
  recent         jsonb not null default '{}'::jsonb,
  updated_at     timestamptz not null default now()
);
alter table public.student_homework
  add column if not exists academy_id uuid references public.mw_academies(id) on delete cascade;

create index if not exists student_homework_academy_idx on public.student_homework(academy_id);

alter table public.student_homework enable row level security;

-- 옛 정책(로그인한 계정 전체 허용)은 허브에서 즉시 위험 → 지운다
drop policy if exists student_homework_teacher_all on public.student_homework;

drop policy if exists student_homework_teacher_read on public.student_homework;
create policy student_homework_teacher_read on public.student_homework for select to authenticated
  using (academy_id = mw_my_academy() and mw_is_teacher());
-- 쓰기 정책 없음 → 선생님 앱도 os_homework_upsert RPC 로만 쓴다

revoke all on table public.student_homework from anon;
revoke all on table public.student_homework from authenticated;
grant select on table public.student_homework to authenticated;

-- 선생님 앱이 학생별 숙제 행을 올린다 (학원 id 는 서버가 mw_my_academy() 로 채운다)
--  · 같은 토큰 행이 다른 학원에 있으면 건드리지 않는다(where academy_id = v_ac)
--  · 숙제 날짜/항목이 바뀌면 학생 체크(checks)를 비운다
create or replace function public.os_homework_upsert(p_rows jsonb)
returns jsonb
language plpgsql security definer set search_path = public as $$
declare
  v_ac    uuid := mw_my_academy();
  v_row   jsonb;
  v_token text;
  v_date  text;
  v_count int := 0;
begin
  perform mw_need_teacher();
  if v_ac is null then raise exception '학원 정보를 찾을 수 없습니다.'; end if;
  if p_rows is null or jsonb_typeof(p_rows) <> 'array' then
    raise exception '숙제 행 형식이 올바르지 않습니다.';
  end if;
  if jsonb_array_length(p_rows) > 200 then
    raise exception '한 번에 200행 이하만 올릴 수 있습니다.';
  end if;

  for v_row in select value from jsonb_array_elements(p_rows) loop
    if jsonb_typeof(v_row) <> 'object' then continue; end if;
    if octet_length(v_row::text) > 524288 then continue; end if;
    v_token := left(btrim(coalesce(v_row ->> 'token', '')), 64);
    if length(v_token) < 8 then continue; end if;
    if coalesce(jsonb_typeof(v_row -> 'homework_items'), 'null') <> 'array' then continue; end if;
    v_date := coalesce(v_row ->> 'homework_date', '');

    insert into public.student_homework(
      token, academy_id, student_name, class_name, homework_date,
      homework_items, checks, tracks, recent, updated_at)
    values (
      v_token, v_ac,
      left(coalesce(v_row ->> 'student_name', ''), 80),
      left(coalesce(v_row ->> 'class_name', ''), 120),
      case when v_date ~ '^[0-9]{4}-[0-9]{2}-[0-9]{2}$' then left(v_date, 10)::date else null end,
      v_row -> 'homework_items',
      '{}'::jsonb,
      case when jsonb_typeof(v_row -> 'tracks') = 'array' then v_row -> 'tracks' else '[]'::jsonb end,
      case when jsonb_typeof(v_row -> 'recent') = 'object' then v_row -> 'recent' else '{}'::jsonb end,
      now())
    on conflict (token) do update set
      academy_id     = excluded.academy_id,
      student_name   = excluded.student_name,
      class_name     = excluded.class_name,
      checks         = case when public.student_homework.homework_date is distinct from excluded.homework_date
                              or public.student_homework.homework_items is distinct from excluded.homework_items
                            then '{}'::jsonb else public.student_homework.checks end,
      homework_date  = excluded.homework_date,
      homework_items = excluded.homework_items,
      tracks         = excluded.tracks,
      recent         = excluded.recent,
      updated_at     = now()
    where public.student_homework.academy_id = v_ac;

    if found then v_count := v_count + 1; end if;
  end loop;

  return jsonb_build_object('ok', true, 'count', v_count);
end $$;

-- 학생 포털(로그인 없음 · 토큰이 곧 비밀번호): 자기 토큰의 행만 읽고, 자기 숙제 항목의 체크만 바꾼다
create or replace function public.get_student_homework(p_token text)
returns jsonb
language sql stable security definer set search_path = public as $$
  select jsonb_build_object(
    'student_name', student_name,
    'class_name', class_name,
    'homework_date', homework_date,
    'homework_items', homework_items,
    'checks', checks,
    'tracks', tracks,
    'recent', recent,
    'updated_at', updated_at
  )
  from public.student_homework
  where token = p_token and p_token is not null and length(p_token) >= 8
  limit 1;
$$;

create or replace function public.set_student_homework_checks(p_token text, p_checks jsonb)
returns jsonb
language plpgsql security definer set search_path = public as $$
declare
  v_items jsonb;
  v_clean jsonb := '{}'::jsonb;
  v_item  jsonb;
  v_id    text;
begin
  select homework_items into v_items from public.student_homework where token = p_token;
  if not found then return jsonb_build_object('ok', false, 'error', 'not_found'); end if;
  if p_checks is null or jsonb_typeof(p_checks) <> 'object' then p_checks := '{}'::jsonb; end if;
  for v_item in select value from jsonb_array_elements(coalesce(v_items, '[]'::jsonb)) loop
    v_id := v_item ->> 'id';
    if v_id is not null and (p_checks ->> v_id) = 'true' then
      v_clean := v_clean || jsonb_build_object(v_id, true);
    end if;
  end loop;
  update public.student_homework set checks = v_clean where token = p_token;
  return jsonb_build_object('ok', true, 'checks', v_clean);
end $$;

-- ---------------------------------------------------------------------
-- ⑤ Growth Archive 파일 버킷 os-archive — {academy_id}/{student_id}/{file}
-- ---------------------------------------------------------------------
insert into storage.buckets (id, name, public, file_size_limit, allowed_mime_types)
values ('os-archive', 'os-archive', false, 26214400,
        array['image/jpeg', 'image/png', 'image/webp', 'application/pdf'])
on conflict (id) do update
  set public = false,
      file_size_limit = excluded.file_size_limit,
      allowed_mime_types = excluded.allowed_mime_types;

drop policy if exists os_archive_rw on storage.objects;
create policy os_archive_rw on storage.objects for all to authenticated
  using (bucket_id = 'os-archive'
         and (storage.foldername(name))[1] = mw_my_academy()::text
         and mw_is_teacher())
  with check (bucket_id = 'os-archive'
         and (storage.foldername(name))[1] = mw_my_academy()::text
         and mw_is_teacher());

-- ---------------------------------------------------------------------
-- ⑥ 함수 실행 권한
-- ---------------------------------------------------------------------
revoke all on function public.os_pull() from public, anon;
revoke all on function public.os_version() from public, anon;
revoke all on function public.os_push(jsonb, int, boolean) from public, anon;
revoke all on function public.os_snapshot_save(jsonb, int) from public, anon;
revoke all on function public.os_snapshot_list() from public, anon;
revoke all on function public.os_snapshot_get(date) from public, anon;
revoke all on function public.os_homework_upsert(jsonb) from public, anon;

grant execute on function public.os_pull() to authenticated;
grant execute on function public.os_version() to authenticated;
grant execute on function public.os_push(jsonb, int, boolean) to authenticated;
grant execute on function public.os_snapshot_save(jsonb, int) to authenticated;
grant execute on function public.os_snapshot_list() to authenticated;
grant execute on function public.os_snapshot_get(date) to authenticated;
grant execute on function public.os_homework_upsert(jsonb) to authenticated;

revoke all on function public.get_student_homework(text) from public;
revoke all on function public.set_student_homework_checks(text, jsonb) from public;
grant execute on function public.get_student_homework(text) to anon, authenticated;
grant execute on function public.set_student_homework_checks(text, jsonb) to anon, authenticated;

-- 새 함수·테이블이 API 에 바로 보이도록 스키마 캐시를 새로 읽게 한다
notify pgrst, 'reload schema';
