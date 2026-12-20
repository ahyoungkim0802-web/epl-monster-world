-- =====================================================================
-- MONSTER WORLD · 학원 세팅 자동화 (온보딩 어드민) 마이그레이션
--   표준 세팅 템플릿(단어장·보상 상점·기준 설정) → 승인 한 번 → 새 학원으로 복사
--   구매자(원장) 신청 접수 · 선생님/학생 초대 코드 · 학생 초대 링크 셀프 입학
-- 대상: schema.sql v2.29 + migration_saas_v1.sql + migration_gifticon_shop.sql 이 적용된 Supabase 프로젝트
-- 작성: 2026-12-20
--
-- 적용 방법
--   1) Supabase 대시보드 → SQL Editor → 이 파일 전체를 붙여 넣고 실행 (한 번에)
--   2) 여러 번 실행해도 안전합니다(idempotent).
--   3) 맨 끝에서 API 캐시를 새로 읽습니다(notify pgrst).
--
-- ⚠ 순서 주의
--   schema.sql을 나중에 다시 실행하면 맨 끝의 함수 권한 부여가 anon 권한을 다시 회수합니다.
--   schema.sql → migration_saas_v1.sql → migration_gifticon_shop.sql → (os_allinone.sql) → 이 파일 순서로 다시 실행하세요.
--
-- 이 파일이 만드는 것
--   ① mw_setup_templates · mw_setup_template_words · mw_setup_template_rewards
--        EPL 학원 데이터를 그대로 복사해 둔 '표준 세팅 템플릿' (기본 키 epl_standard). 한 번만 만들면 끝.
--   ② mw_onboarding_applications   구매자 신청 접수(학원명·원장명·연락처·학생 수·희망 코드·메모) · 상태 · 실패 단계
--   ③ mw_academy_secrets.join_code  학원별 학생 초대 코드(선생님 코드와 별개) — 학생 셀프 입학 링크용
--   ④ 함수(공개 · anon)   mw_apply_inquiry(신청 접수) · mw_join_info(초대 링크 확인)
--   ⑤ 함수(본사 원장)     mw_ops_onboarding_list · mw_ops_onboarding_approve · mw_ops_onboarding_reject
--                        mw_ops_template_get · mw_ops_template_snapshot · mw_ops_template_reward_save/delete/seed
--   ⑥ 함수(선생님/원장)   mw_join_student(학생 셀프 입학) · mw_join_link_get · mw_join_code_reset(원장)
--
-- 규칙
--   · 승인(mw_ops_onboarding_approve)은 한 트랜잭션입니다. 중간에 실패하면 그 안의 변경(학원·시크릿·단어·보상·설정)은
--     전부 롤백되고, 신청 행에 status='failed' · error_step · error_message 만 남습니다. 화면은 멈춘 단계를 보여 줍니다.
--   · 템플릿 → 학원은 '복사'입니다. 원본 템플릿을 고치거나 다시 만들어도 이미 세팅한 학원의 데이터는 바뀌지 않습니다.
--   · 기존 EPL 학원·재원생 데이터는 읽기만 합니다(템플릿 만들기 = EPL 학원의 mw_words/mw_reward_items/mw_settings 를 읽어 복사).
--   · 결제·청구 없음. 승인된 학원은 단일 요금제(standard · 학생 200명 · 월 19,000원) 상태로 열리고, 입금 확인은 별도입니다.
--   · 이 파일에는 단어 데이터가 들어 있지 않습니다. 단어는 실행 시점에 DB 안에서만 복사됩니다.
-- =====================================================================


-- ---------------------------------------------------------------------
-- ① 표준 세팅 템플릿 테이블
-- ---------------------------------------------------------------------
create table if not exists public.mw_setup_templates (
  id               uuid primary key default gen_random_uuid(),
  key              text unique not null default 'epl_standard',
  name             text not null default 'EPL 표준 세팅',
  version          int  not null default 1,
  source_academy_id uuid references public.mw_academies(id) on delete set null,
  settings         jsonb not null default '{}'::jsonb,   -- mw_settings {key: value}
  created_by       uuid,
  created_at       timestamptz not null default now(),
  updated_at       timestamptz not null default now()
);

create table if not exists public.mw_setup_template_words (
  template_id uuid not null references public.mw_setup_templates(id) on delete cascade,
  book int not null check (book between 1 and 999),
  unit int not null check (unit between 1 and 999),
  no   int not null check (no between 1 and 9999),
  en   text not null,
  ko   text not null,
  primary key (template_id, book, unit, no)
);
create index if not exists mw_setup_template_words_unit on public.mw_setup_template_words(template_id, book, unit);

create table if not exists public.mw_setup_template_rewards (
  id                   uuid primary key default gen_random_uuid(),
  template_id          uuid not null references public.mw_setup_templates(id) on delete cascade,
  title                text not null,
  description          text not null default '',
  cost_points          int  not null default 0 check (cost_points between 0 and 1000000),
  reward_type          text not null default 'custom' check (reward_type in ('custom','giftishow')),
  giftishow_goods_code text,
  stock                int check (stock is null or stock >= 0),
  is_active            boolean not null default true,
  seed_key             text,
  sort                 int not null default 0,
  created_at           timestamptz not null default now()
);
create unique index if not exists mw_setup_template_rewards_seed
  on public.mw_setup_template_rewards(template_id, seed_key) where seed_key is not null;
create index if not exists mw_setup_template_rewards_tpl on public.mw_setup_template_rewards(template_id, sort);

-- ---------------------------------------------------------------------
-- ② 구매자 신청 접수
-- ---------------------------------------------------------------------
create table if not exists public.mw_onboarding_applications (
  id            uuid primary key default gen_random_uuid(),
  academy_name  text not null,
  owner_name    text not null,
  contact       text not null,
  student_count int  not null default 0 check (student_count between 0 and 2000),
  desired_code  text not null default '',
  memo          text not null default '',
  status        text not null default 'pending' check (status in ('pending','approved','rejected','failed')),
  academy_id    uuid references public.mw_academies(id) on delete set null,
  academy_code  text not null default '',
  error_step    text not null default '',
  error_message text not null default '',
  result        jsonb not null default '{}'::jsonb,
  created_at    timestamptz not null default now(),
  decided_at    timestamptz,
  decided_by    uuid,
  updated_at    timestamptz not null default now()
);
create index if not exists mw_onboarding_applications_status on public.mw_onboarding_applications(status, created_at desc);

-- ---------------------------------------------------------------------
-- ③ 학생 초대 코드 컬럼 (선생님 코드와 별개 · 학생 셀프 입학 전용)
-- ---------------------------------------------------------------------
alter table public.mw_academy_secrets add column if not exists join_code text;
create unique index if not exists mw_academy_secrets_join_code
  on public.mw_academy_secrets(join_code) where join_code is not null;

-- ---------------------------------------------------------------------
-- ④ RLS · 권한 (새 테이블은 정책 없음 = 서버 함수로만 접근)
-- ---------------------------------------------------------------------
alter table public.mw_setup_templates          enable row level security;
alter table public.mw_setup_template_words     enable row level security;
alter table public.mw_setup_template_rewards   enable row level security;
alter table public.mw_onboarding_applications  enable row level security;

revoke all on table public.mw_setup_templates         from public, anon, authenticated;
revoke all on table public.mw_setup_template_words    from public, anon, authenticated;
revoke all on table public.mw_setup_template_rewards  from public, anon, authenticated;
revoke all on table public.mw_onboarding_applications from public, anon, authenticated;


-- ---------------------------------------------------------------------
-- ⑤ 내부 도우미
-- ---------------------------------------------------------------------
-- 표준 템플릿 키 (v1: 하나의 공식 템플릿)
create or replace function mw_tpl_key() returns text
language sql immutable as $$ select 'epl_standard'::text $$;

-- 새 초대 코드(학생용) 만들기: 영문 소문자·숫자 8자, 겹치지 않게
create or replace function mw_new_join_code() returns text
language plpgsql volatile security definer set search_path = public as $$
declare v text; n int := 0;
begin
  loop
    v := lower(substr(md5(random()::text || clock_timestamp()::text || coalesce(auth.uid()::text, '')), 1, 8));
    n := n + 1;
    exit when not exists (select 1 from public.mw_academy_secrets where join_code = v) or n > 20;
  end loop;
  return v;
end $$;

-- 새 학원 코드 자동 생성 (원하는 코드가 없을 때): mw + 영문·숫자 5자
create or replace function mw_new_academy_code() returns text
language plpgsql volatile security definer set search_path = public as $$
declare v text; n int := 0;
begin
  loop
    v := 'mw' || substr(md5(random()::text || clock_timestamp()::text), 1, 5);
    n := n + 1;
    exit when mw_code_ok(v) and not exists (select 1 from public.mw_academies where code = v) or n > 40;
  end loop;
  return v;
end $$;

-- 템플릿의 보상 상점 기본 3종(0원 자체 보상)을 지정된 템플릿에 넣습니다(이미 있으면 건너뜀).
create or replace function mw_tpl_seed_defaults(p_template uuid) returns int
language plpgsql security definer set search_path = public as $$
declare n int := 0;
begin
  insert into public.mw_setup_template_rewards(template_id, title, description, cost_points, reward_type, seed_key, sort)
  values
    (p_template, '숙제 1회 면제권',   '선생님께 보여 주면 숙제를 한 번 건너뛸 수 있어요.',  0, 'custom', 'tpl_hw_pass',    10),
    (p_template, '원하는 자리 선택권', '다음 수업에서 앉고 싶은 자리를 내가 고를 수 있어요.', 0, 'custom', 'tpl_seat_pick',  20),
    (p_template, '단어시험 힌트 1회',  '단어시험에서 선생님께 힌트를 한 번 받을 수 있어요.',  0, 'custom', 'tpl_vocab_hint', 30)
  on conflict (template_id, seed_key) where seed_key is not null do nothing;
  get diagnostics n = row_count;
  return n;
end $$;


-- ---------------------------------------------------------------------
-- ⑥ 공개(anon) 함수 — 구매자 신청 접수 · 학생 초대 링크 확인
-- ---------------------------------------------------------------------
-- 구매자(원장)용 세팅 신청 접수. 로그인 없이 호출합니다.
create or replace function mw_apply_inquiry(
  p_academy_name text, p_owner_name text, p_contact text, p_student_count int,
  p_code text default '', p_memo text default '')
returns jsonb
language plpgsql security definer set search_path = public as $$
declare v_name text := btrim(coalesce(p_academy_name, ''));
        v_owner text := btrim(coalesce(p_owner_name, ''));
        v_contact text := btrim(coalesce(p_contact, ''));
        v_code text := lower(btrim(coalesce(p_code, '')));
        v_memo text := btrim(coalesce(p_memo, ''));
        v_cnt int; v_id uuid;
begin
  if char_length(v_name) not between 1 and 40 then
    raise exception '학원 이름은 1~40자로 입력해 주세요.'; end if;
  if char_length(v_owner) not between 1 and 20 then
    raise exception '원장님 성함은 1~20자로 입력해 주세요.'; end if;
  if char_length(v_contact) not between 3 and 60 then
    raise exception '연락처는 3~60자로 입력해 주세요. (전화번호·카카오톡·메일)'; end if;
  if p_student_count is null or p_student_count not between 1 and 2000 then
    raise exception '학생 수는 1~2000명 사이로 입력해 주세요.'; end if;
  if char_length(v_memo) > 200 then
    raise exception '참고 내용은 200자까지 입력할 수 있습니다.'; end if;
  if v_code <> '' then
    if not mw_code_ok(v_code) then
      raise exception '학원 코드는 영문 소문자·숫자 3~12자이며 예약어는 쓸 수 없습니다.'; end if;
    if exists (select 1 from public.mw_academies where code = v_code) then
      raise exception '이미 쓰고 있는 학원 코드입니다. 다른 코드로 입력해 주세요.'; end if;
  end if;

  -- 같은 내용이 10분 안에 두 번 들어오면(재클릭) 새로 쌓지 않습니다.
  select id into v_id from public.mw_onboarding_applications
   where status = 'pending' and academy_name = v_name and contact = v_contact
     and created_at > now() - interval '10 minutes'
   order by created_at desc limit 1;
  if v_id is not null then
    return jsonb_build_object('ok', true, 'repeated', true);
  end if;

  -- 하루 접수 상한(남용 완화)
  begin
    select count(*) into v_cnt from public.mw_onboarding_applications
     where created_at > (date_trunc('day', now() at time zone 'Asia/Seoul') at time zone 'Asia/Seoul');
  exception when others then v_cnt := 0;
  end;
  if v_cnt >= 50 then
    raise exception '오늘 신청이 많습니다. 잠시 후 다시 시도하거나 운영사에 문의해 주세요.';
  end if;

  insert into public.mw_onboarding_applications(academy_name, owner_name, contact, student_count, desired_code, memo)
  values (v_name, v_owner, v_contact, p_student_count, v_code, v_memo)
  returning id into v_id;

  return jsonb_build_object('ok', true, 'id', v_id);
end $$;

-- 학생 초대 링크 확인(anon): 학원 코드 + 초대 코드가 맞을 때만 학원 이름과 정원 상태를 알려 줍니다.
create or replace function mw_join_info(p_code text, p_join text) returns jsonb
language plpgsql volatile security definer set search_path = public as $$
declare a public.mw_academies; s public.mw_academy_secrets; v_cnt int;
begin
  select sec.* into s
    from public.mw_academy_secrets sec
    join public.mw_academies ac on ac.id = sec.academy_id
   where ac.code = lower(btrim(coalesce(p_code, '')))
     and ac.active
     and sec.join_code is not null
     and sec.join_code = lower(btrim(coalesce(p_join, '')));
  if not found then
    perform pg_sleep(0.3);
    return jsonb_build_object('ok', false, 'reason', 'invalid');
  end if;
  select * into a from public.mw_academies where id = s.academy_id;
  select count(*) into v_cnt from public.mw_profiles
   where academy_id = a.id and role = 'student' and active;
  return jsonb_build_object('ok', true, 'academy_name', a.name, 'code', a.code,
                            'full', (v_cnt >= a.max_students));
end $$;


-- ---------------------------------------------------------------------
-- ⑦ 학생 셀프 입학 · 초대 링크 (선생님 · 원장)
-- ---------------------------------------------------------------------
-- 가입 직후(비활성 학생 프로필) 초대 코드를 확인하고 바로 입학 처리합니다.
create or replace function mw_join_student(p_join text, p_name text default '') returns jsonb
language plpgsql security definer set search_path = public as $$
declare v_uid uuid := auth.uid();
        pr public.mw_profiles; a public.mw_academies; sec public.mw_academy_secrets;
        v_cnt int; v_teacher uuid; v_name text; v_first record;
begin
  if v_uid is null then raise exception '로그인이 필요합니다.'; end if;
  select * into pr from public.mw_profiles where id = v_uid for update;
  if not found then raise exception '계정 정보를 찾을 수 없습니다. 학원에 문의해 주세요.'; end if;
  if pr.role = 'teacher' then raise exception '이미 선생님 계정입니다.'; end if;
  select * into a from public.mw_academies where id = pr.academy_id;
  select * into sec from public.mw_academy_secrets where academy_id = pr.academy_id;
  if a.id is null or not a.active then raise exception '학원이 이용 중지 상태입니다. 학원에 문의해 주세요.'; end if;
  if sec.join_code is null or sec.join_code <> lower(btrim(coalesce(p_join, ''))) then
    perform pg_sleep(0.5);
    raise exception '초대 코드가 올바르지 않습니다. 학원에 새 초대 링크를 요청해 주세요.';
  end if;
  if pr.active then
    return jsonb_build_object('ok', true, 'already', true, 'code', a.code, 'name', a.name);
  end if;
  select count(*) into v_cnt from public.mw_profiles
   where academy_id = pr.academy_id and role = 'student' and active and id <> pr.id;
  if v_cnt >= a.max_students then
    if a.billing_status = 'trial' and not a.is_owner then
      raise exception '무료 체험 정원(%명)을 모두 사용했습니다. 학원에 문의해 주세요.', a.max_students; end if;
    raise exception '학생 정원(%명)을 모두 사용했습니다. 학원에 문의해 주세요.', a.max_students;
  end if;

  v_name := left(btrim(coalesce(p_name, '')), 20);
  if v_name = '' then v_name := left(coalesce(nullif(pr.display_name, ''), pr.login_id), 20); end if;

  -- 담당 선생님: 원장 우선, 없으면 가장 먼저 만든 선생님
  select id into v_teacher from public.mw_profiles
   where academy_id = pr.academy_id and role = 'teacher' and is_admin and active
   order by created_at, id limit 1;
  if v_teacher is null then
    select id into v_teacher from public.mw_profiles
     where academy_id = pr.academy_id and role = 'teacher' and active
     order by created_at, id limit 1;
  end if;

  update public.mw_profiles
     set active = true, role = 'student', display_name = v_name,
         teacher_id = coalesce(teacher_id, v_teacher)
   where id = pr.id;

  -- 단어장을 복사해 둔 학원이면 첫 권·첫 Unit 에서 바로 시작하게 해 둡니다(아직 위치가 없을 때만).
  if not exists (select 1 from public.mw_word_pos where student_id = pr.id) then
    select w.book, w.unit into v_first
      from public.mw_words w
     where w.academy_id = pr.academy_id
     order by w.book, w.unit limit 1;
    if v_first.book is not null then
      insert into public.mw_word_pos(student_id, book, unit, start_book, start_unit, updated_by)
      values (pr.id, v_first.book, v_first.unit, v_first.book, v_first.unit, v_uid)
      on conflict (student_id) do nothing;
    end if;
  end if;

  perform mw_log('join_student', pr.id, jsonb_build_object('code', a.code));
  return jsonb_build_object('ok', true, 'code', a.code, 'name', a.name);
end $$;

-- 선생님: 우리 학원 학생 초대 코드 조회(학생 초대 링크용)
create or replace function mw_join_link_get() returns jsonb
language plpgsql stable security definer set search_path = public as $$
declare v_ac uuid := mw_my_academy(); v_jc text; v_code text;
begin
  perform mw_need_teacher();
  select join_code into v_jc from public.mw_academy_secrets where academy_id = v_ac;
  select code into v_code from public.mw_academies where id = v_ac;
  return jsonb_build_object('ok', true, 'academy_code', v_code, 'join_code', coalesce(v_jc, ''));
end $$;

-- 원장: 학생 초대 코드 새 발급 / 재발급 (예전 링크는 무효)
create or replace function mw_join_code_reset() returns jsonb
language plpgsql security definer set search_path = public as $$
declare v_ac uuid := mw_my_academy(); v_jc text; v_tc text;
begin
  if not mw_is_admin() then raise exception '원장 계정에서만 학생 초대 코드를 바꿀 수 있습니다.'; end if;
  v_jc := mw_new_join_code();
  v_tc := upper(substr(md5(random()::text || clock_timestamp()::text), 1, 8));
  insert into public.mw_academy_secrets(academy_id, teacher_code, join_code)
  values (v_ac, v_tc, v_jc)
  on conflict (academy_id) do update set join_code = excluded.join_code;
  perform mw_log('join_code_reset', null, jsonb_build_object('code', v_ac));
  return jsonb_build_object('ok', true, 'join_code', v_jc);
end $$;


-- ---------------------------------------------------------------------
-- ⑧ 본사(운영자) 함수 — 모두 mw_is_owner() 검사
-- ---------------------------------------------------------------------
-- 표준 템플릿: EPL 학원의 현재 단어장·보상 상점·기준 설정을 읽어 템플릿으로 복사합니다(원본은 그대로).
create or replace function mw_ops_template_snapshot(p_from_code text default 'epl', p_name text default null)
returns jsonb
language plpgsql security definer set search_path = public as $$
declare src public.mw_academies; v_tpl uuid; v_ver int;
        v_words int := 0; v_rewards int := 0; v_settings int := 0; v_books int := 0;
begin
  if not mw_is_owner() then raise exception '본사 원장 계정에서만 표준 템플릿을 만들 수 있습니다.'; end if;
  select * into src from public.mw_academies where code = lower(btrim(coalesce(nullif(p_from_code, ''), 'epl')));
  if not found then raise exception '원본 학원을 찾을 수 없습니다. (학원 코드 %)', p_from_code; end if;

  select count(*) into v_words from public.mw_words where academy_id = src.id;
  if v_words = 0 then
    raise exception '원본 학원(코드 %)에 단어장이 없습니다. 단어를 먼저 올려 주세요.', src.code;
  end if;

  select id into v_tpl from public.mw_setup_templates where key = 'epl_standard' for update;
  if v_tpl is null then
    insert into public.mw_setup_templates(key, name, version, source_academy_id, settings, created_by)
    values ('epl_standard', coalesce(nullif(btrim(coalesce(p_name, '')), ''), 'EPL 표준 세팅'), 1, src.id,
            coalesce((select jsonb_object_agg(s.key, s.value) from public.mw_settings s where s.academy_id = src.id), '{}'::jsonb),
            auth.uid())
    returning id into v_tpl;
    v_ver := 1;
  else
    select version into v_ver from public.mw_setup_templates where id = v_tpl;
    v_ver := v_ver + 1;
    update public.mw_setup_templates
       set name = coalesce(nullif(btrim(coalesce(p_name, '')), ''), name),
           source_academy_id = src.id,
           settings = coalesce((select jsonb_object_agg(s.key, s.value) from public.mw_settings s where s.academy_id = src.id), '{}'::jsonb),
           version = v_ver,
           updated_at = now(),
           created_by = coalesce(created_by, auth.uid())
     where id = v_tpl;
  end if;

  delete from public.mw_setup_template_words where template_id = v_tpl;
  insert into public.mw_setup_template_words(template_id, book, unit, no, en, ko)
  select v_tpl, w.book, w.unit, w.no, w.en, w.ko from public.mw_words w where w.academy_id = src.id;
  get diagnostics v_words = row_count;

  delete from public.mw_setup_template_rewards where template_id = v_tpl;
  insert into public.mw_setup_template_rewards(template_id, title, description, cost_points, reward_type,
        giftishow_goods_code, stock, is_active, seed_key, sort)
  select v_tpl, r.title, r.description, r.cost_points, r.reward_type,
         r.giftishow_goods_code, r.stock, r.is_active, r.seed_key, r.sort
    from public.mw_reward_items r where r.academy_id = src.id
   order by r.sort, r.created_at;
  get diagnostics v_rewards = row_count;
  if v_rewards = 0 then
    -- 원본 학원에 보상 상점이 비어 있으면 기본 0원 자체 보상 3종으로 템플릿을 채웁니다.
    v_rewards := v_rewards + mw_tpl_seed_defaults(v_tpl);
  end if;

  select count(distinct book) into v_books from public.mw_setup_template_words where template_id = v_tpl;
  select count(*) into v_settings from public.mw_setup_templates t, jsonb_object_keys(t.settings) where t.id = v_tpl;

  perform mw_log('template_snapshot', null,
    jsonb_build_object('source', src.code, 'template', v_tpl, 'version', v_ver, 'words', v_words, 'rewards', v_rewards, 'settings', v_settings));
  return jsonb_build_object('ok', true, 'id', v_tpl, 'version', v_ver, 'source', src.code,
                            'words', v_words, 'rewards', v_rewards, 'settings', v_settings, 'books', v_books);
end $$;

-- 표준 템플릿 조회(본사 원장): 요약 + 단어 권·Unit 요약 + 보상 상품 목록 + 기준 설정
create or replace function mw_ops_template_get() returns jsonb
language plpgsql stable security definer set search_path = public as $$
declare t public.mw_setup_templates; v_src text; v_total int := 0;
begin
  if not mw_is_owner() then raise exception '본사 원장 계정에서만 표준 템플릿을 볼 수 있습니다.'; end if;
  select * into t from public.mw_setup_templates where key = 'epl_standard';
  if not found then
    return jsonb_build_object('ok', true, 'exists', false);
  end if;
  select code into v_src from public.mw_academies where id = t.source_academy_id;
  select count(*) into v_total from public.mw_setup_template_words where template_id = t.id;
  return jsonb_build_object(
    'ok', true, 'exists', true, 'id', t.id, 'key', t.key, 'name', t.name, 'version', t.version,
    'source_academy_code', coalesce(v_src, ''), 'updated_at', t.updated_at, 'created_at', t.created_at,
    'settings', coalesce(t.settings, '{}'::jsonb),
    'words', jsonb_build_object(
      'total', v_total,
      'books', coalesce((select jsonb_agg(jsonb_build_object('book', b.book, 'units', b.units, 'words', b.words) order by b.book)
                           from (select book, count(distinct unit)::int as units, count(*)::int as words
                                   from public.mw_setup_template_words where template_id = t.id group by book) b), '[]'::jsonb)),
    'rewards', coalesce((select jsonb_agg(jsonb_build_object(
        'id', r.id, 'title', r.title, 'description', r.description, 'cost_points', r.cost_points,
        'reward_type', r.reward_type, 'giftishow_goods_code', r.giftishow_goods_code,
        'stock', r.stock, 'is_active', r.is_active, 'seed_key', r.seed_key, 'sort', r.sort) order by r.sort, r.created_at)
      from public.mw_setup_template_rewards r where r.template_id = t.id), '[]'::jsonb)
  );
end $$;

-- 템플릿 보상 상품 추가/수정 (본사 원장) — mw_reward_item_save 와 같은 검증
create or replace function mw_ops_template_reward_save(p_id uuid, p_data jsonb) returns jsonb
language plpgsql security definer set search_path = public as $$
declare v_tpl uuid; d jsonb := coalesce(p_data, '{}'::jsonb); it public.mw_setup_template_rewards; v_id uuid;
        v_title text; v_desc text; v_cost int; v_type text; v_code text; v_stock int; v_active boolean; v_sort int;
begin
  if not mw_is_owner() then raise exception '본사 원장 계정에서만 표준 템플릿을 고칠 수 있습니다.'; end if;
  select id into v_tpl from public.mw_setup_templates where key = 'epl_standard';
  if v_tpl is null then raise exception '표준 세팅 템플릿이 아직 없습니다.'; end if;
  if jsonb_typeof(d) <> 'object' or exists (
       select 1 from jsonb_object_keys(d) k
        where k not in ('title','description','cost_points','reward_type','giftishow_goods_code','stock','is_active','sort')) then
    raise exception '고칠 수 없는 항목이 있습니다.';
  end if;
  if p_id is not null then
    select * into it from public.mw_setup_template_rewards where id = p_id and template_id = v_tpl for update;
    if not found then raise exception '템플릿 보상 상품을 찾을 수 없습니다.'; end if;
  end if;

  v_title := btrim(coalesce(case when d ? 'title' then d ->> 'title' else it.title end, ''));
  if char_length(v_title) not between 1 and 40 then
    raise exception '보상 이름은 1~40자로 입력해 주세요.'; end if;
  v_desc := btrim(coalesce(case when d ? 'description' then d ->> 'description' else it.description end, ''));
  if char_length(v_desc) > 200 then raise exception '설명은 200자까지 입력할 수 있습니다.'; end if;

  if d ? 'cost_points' then
    if coalesce(d ->> 'cost_points', '') !~ '^[0-9]{1,7}$' then
      raise exception '필요 포인트는 0 이상의 숫자로 입력해 주세요.'; end if;
    v_cost := (d ->> 'cost_points')::int;
  else v_cost := coalesce(it.cost_points, 0); end if;
  if v_cost > 1000000 then raise exception '필요 포인트는 1,000,000 이하로 입력해 주세요.'; end if;

  v_type := coalesce(case when d ? 'reward_type' then d ->> 'reward_type' else it.reward_type end, 'custom');
  if v_type not in ('custom', 'giftishow') then raise exception '보상 종류가 올바르지 않습니다.'; end if;

  v_code := nullif(btrim(coalesce(case when d ? 'giftishow_goods_code' then d ->> 'giftishow_goods_code' else it.giftishow_goods_code end, '')), '');
  if v_type = 'giftishow' then
    if v_code is null or v_code !~ '^[A-Za-z0-9_-]{3,40}$' then
      raise exception '기프티쇼 상품코드를 확인해 주세요. (영문·숫자 3~40자)'; end if;
  else v_code := null; end if;

  if d ? 'stock' then
    if jsonb_typeof(d -> 'stock') = 'null' or coalesce(d ->> 'stock', '') = '' then v_stock := null;
    elsif coalesce(d ->> 'stock', '') !~ '^[0-9]{1,6}$' then raise exception '수량은 0 이상의 숫자로 입력하거나 비워 두세요.';
    else v_stock := (d ->> 'stock')::int; end if;
  else v_stock := it.stock; end if;

  if d ? 'is_active' then
    if jsonb_typeof(d -> 'is_active') <> 'boolean' then raise exception '판매 여부가 올바르지 않습니다.'; end if;
    v_active := (d ->> 'is_active')::boolean;
  else v_active := coalesce(it.is_active, true); end if;

  if d ? 'sort' then
    if coalesce(d ->> 'sort', '') !~ '^-?[0-9]{1,4}$' then raise exception '정렬 값이 올바르지 않습니다.'; end if;
    v_sort := (d ->> 'sort')::int;
  else v_sort := coalesce(it.sort, 0); end if;

  if p_id is null then
    insert into public.mw_setup_template_rewards(template_id, title, description, cost_points, reward_type,
          giftishow_goods_code, stock, is_active, sort)
    values (v_tpl, v_title, v_desc, v_cost, v_type, v_code, v_stock, v_active, v_sort)
    returning id into v_id;
  else
    v_id := p_id;
    update public.mw_setup_template_rewards set
      title = v_title, description = v_desc, cost_points = v_cost, reward_type = v_type,
      giftishow_goods_code = v_code, stock = v_stock, is_active = v_active, sort = v_sort
     where id = v_id and template_id = v_tpl;
  end if;
  update public.mw_setup_templates set updated_at = now() where id = v_tpl;
  perform mw_log('template_reward_save', null, jsonb_build_object('item', v_id, 'title', v_title));
  return (select to_jsonb(r) from public.mw_setup_template_rewards r where r.id = v_id);
end $$;

-- 템플릿 보상 상품 삭제 (본사 원장)
create or replace function mw_ops_template_reward_delete(p_id uuid) returns jsonb
language plpgsql security definer set search_path = public as $$
declare v_tpl uuid; it public.mw_setup_template_rewards;
begin
  if not mw_is_owner() then raise exception '본사 원장 계정에서만 표준 템플릿을 고칠 수 있습니다.'; end if;
  select id into v_tpl from public.mw_setup_templates where key = 'epl_standard';
  if v_tpl is null then raise exception '표준 세팅 템플릿이 아직 없습니다.'; end if;
  select * into it from public.mw_setup_template_rewards where id = p_id and template_id = v_tpl for update;
  if not found then raise exception '템플릿 보상 상품을 찾을 수 없습니다.'; end if;
  delete from public.mw_setup_template_rewards where id = p_id;
  update public.mw_setup_templates set updated_at = now() where id = v_tpl;
  perform mw_log('template_reward_delete', null, jsonb_build_object('item', p_id, 'title', it.title));
  return jsonb_build_object('ok', true);
end $$;

-- 템플릿에 추천 0원 보상 3종 더하기 (본사 원장 · 이미 있으면 건너뜀)
create or replace function mw_ops_template_reward_seed() returns jsonb
language plpgsql security definer set search_path = public as $$
declare v_tpl uuid; n int := 0;
begin
  if not mw_is_owner() then raise exception '본사 원장 계정에서만 표준 템플릿을 고칠 수 있습니다.'; end if;
  select id into v_tpl from public.mw_setup_templates where key = 'epl_standard';
  if v_tpl is null then raise exception '표준 세팅 템플릿이 아직 없습니다.'; end if;
  n := mw_tpl_seed_defaults(v_tpl);
  return jsonb_build_object('ok', true, 'added', n);
end $$;

-- 신청 목록 조회 (본사 원장) — 승인 대기 · 실패 · 완료(초대 코드 포함)
create or replace function mw_ops_onboarding_list() returns jsonb
language plpgsql stable security definer set search_path = public as $$
declare v_apps jsonb; v_counts jsonb;
begin
  if not mw_is_owner() then raise exception '본사 원장 계정에서만 신청 목록을 볼 수 있습니다.'; end if;
  select coalesce(jsonb_agg(jsonb_build_object(
      'id', a.id, 'academy_name', a.academy_name, 'owner_name', a.owner_name, 'contact', a.contact,
      'student_count', a.student_count, 'desired_code', a.desired_code, 'memo', a.memo,
      'status', a.status, 'academy_code', a.academy_code, 'error_step', a.error_step, 'error_message', a.error_message,
      'result', a.result, 'created_at', a.created_at, 'decided_at', a.decided_at,
      'teacher_code', case when a.status = 'approved' then coalesce(s.teacher_code, '') else '' end,
      'join_code',    case when a.status = 'approved' then coalesce(s.join_code, '') else '' end
    ) order by case a.status when 'pending' then 0 when 'failed' then 1 when 'approved' then 2 else 3 end,
               a.created_at desc), '[]'::jsonb)
    into v_apps
    from (select * from public.mw_onboarding_applications order by created_at desc limit 200) a
    left join public.mw_academy_secrets s on s.academy_id = a.academy_id;

  select jsonb_build_object(
      'pending',  count(*) filter (where status = 'pending'),
      'approved', count(*) filter (where status = 'approved'),
      'failed',   count(*) filter (where status = 'failed'),
      'rejected', count(*) filter (where status = 'rejected'))
    into v_counts
    from public.mw_onboarding_applications;

  return jsonb_build_object('ok', true, 'applications', v_apps, 'counts', v_counts);
end $$;

-- 신청 승인 → 학원 생성 + 템플릿 복사(단어·보상·설정) + 초대 코드 발급. 한 트랜잭션.
--   실패하면 그 안의 변경을 모두 되돌리고 신청 행에 status='failed' · error_step · error_message 를 남긴 뒤
--   {ok:false, step, error} 를 돌려줍니다(화면이 멈춘 단계를 보여 줌).
create or replace function mw_ops_onboarding_approve(p_id uuid, p_code text default null) returns jsonb
language plpgsql security definer set search_path = public as $$
declare a public.mw_onboarding_applications;
        v_tpl public.mw_setup_templates;
        v_code text; v_ac uuid; v_tc text; v_jc text;
        v_step text := 'check';
        v_words int := 0; v_rewards int := 0; v_settings int := 0;
begin
  if not mw_is_owner() then raise exception '본사 원장 계정에서만 신청을 승인할 수 있습니다.'; end if;
  select * into a from public.mw_onboarding_applications where id = p_id for update;
  if not found then raise exception '신청을 찾을 수 없습니다.'; end if;
  if a.status = 'approved' then
    select coalesce(s.teacher_code, ''), coalesce(s.join_code, '') into v_tc, v_jc
      from public.mw_academy_secrets s where s.academy_id = a.academy_id;
    return jsonb_build_object('ok', true, 'already', true, 'id', a.id, 'code', a.academy_code,
      'academy_id', a.academy_id, 'academy_name', a.academy_name, 'teacher_code', v_tc, 'join_code', v_jc,
      'result', a.result);
  end if;
  if a.status = 'rejected' then raise exception '거절한 신청입니다.'; end if;

  v_code := coalesce(lower(btrim(coalesce(nullif(p_code, ''), nullif(a.desired_code, '')))), '');

  begin
    -- 1) 학원 코드 확인
    v_step := 'code';
    if v_code = '' then v_code := mw_new_academy_code(); end if;
    if not mw_code_ok(v_code) then
      raise exception '학원 코드는 영문 소문자·숫자 3~12자이며 예약어는 쓸 수 없습니다.'; end if;
    if exists (select 1 from public.mw_academies where code = v_code) then
      raise exception '이미 있는 학원 코드입니다. 다른 코드로 다시 시도해 주세요.'; end if;

    -- 2) 표준 템플릿 확인
    v_step := 'template';
    select * into v_tpl from public.mw_setup_templates where key = 'epl_standard';
    if not found then
      raise exception '표준 세팅 템플릿이 아직 없습니다. [EPL 원본으로 템플릿 만들기]를 먼저 실행해 주세요.'; end if;
    if not exists (select 1 from public.mw_setup_template_words where template_id = v_tpl.id) then
      raise exception '표준 템플릿에 단어장이 없습니다. [EPL 원본으로 템플릿 새로 만들기]를 실행해 주세요.'; end if;
    if not exists (select 1 from public.mw_setup_template_rewards where template_id = v_tpl.id) then
      raise exception '표준 템플릿에 보상 상점이 비어 있습니다. 템플릿에서 보상을 추가하거나 다시 만들어 주세요.'; end if;

    -- 3) 학원(테넌트) 생성 — 단일 요금제(standard · 학생 200명 · 월 19,000원)로 열고, 결제 확인은 별도
    v_step := 'academy';
    insert into public.mw_academies(code, name, plan, price_krw, max_students, billing_status, billing_contact,
                                    preset, is_owner, memo)
    values (v_code, left(a.academy_name, 40), 'standard', mw_plan_price('standard'), mw_plan_cap('standard'), 'active',
            left(a.contact, 60), 'epl', false,
            left('온보딩 승인 ' || to_char(now() at time zone 'Asia/Seoul', 'YYYY-MM-DD')
                 || ' · 학생 ' || a.student_count || '명 · 결제 확인 필요', 500))
    returning id into v_ac;

    -- 4) 선생님 코드 · 학생 초대 코드
    v_step := 'secrets';
    v_tc := upper(substr(md5(random()::text || clock_timestamp()::text || v_ac::text), 1, 8));
    v_jc := mw_new_join_code();
    insert into public.mw_academy_secrets(academy_id, teacher_code, join_code) values (v_ac, v_tc, v_jc);

    -- 5) 단어장 복사
    v_step := 'words';
    insert into public.mw_words(academy_id, book, unit, no, en, ko)
    select v_ac, w.book, w.unit, w.no, w.en, w.ko
      from public.mw_setup_template_words w where w.template_id = v_tpl.id;
    get diagnostics v_words = row_count;
    if v_words = 0 then raise exception '단어장 복사 결과가 0개입니다.'; end if;

    -- 6) 보상 상점 복사
    v_step := 'rewards';
    insert into public.mw_reward_items(academy_id, title, description, cost_points, reward_type,
          giftishow_goods_code, stock, is_active, seed_key, sort, created_by)
    select v_ac, r.title, r.description, r.cost_points, r.reward_type,
           r.giftishow_goods_code, r.stock, r.is_active, r.seed_key, r.sort, auth.uid()
      from public.mw_setup_template_rewards r where r.template_id = v_tpl.id;
    get diagnostics v_rewards = row_count;
    if v_rewards = 0 then raise exception '보상 상점 복사 결과가 0개입니다.'; end if;

    -- 7) 기준 설정 복사
    v_step := 'settings';
    insert into public.mw_settings(academy_id, key, value, updated_by)
    select v_ac, e.key, e.value, auth.uid()
      from jsonb_each(v_tpl.settings) e;
    get diagnostics v_settings = row_count;

    -- 8) 마무리
    v_step := 'finish';
    update public.mw_onboarding_applications
       set status = 'approved', academy_id = v_ac, academy_code = v_code,
           error_step = '', error_message = '', decided_at = now(), decided_by = auth.uid(), updated_at = now(),
           result = jsonb_build_object('words', v_words, 'rewards', v_rewards, 'settings', v_settings,
                                       'template_version', v_tpl.version, 'plan', 'standard',
                                       'max_students', mw_plan_cap('standard'))
     where id = a.id;
    perform mw_log('onboarding_approve', v_ac,
      jsonb_build_object('application', a.id, 'code', v_code, 'words', v_words, 'rewards', v_rewards, 'settings', v_settings));

    return jsonb_build_object('ok', true, 'id', a.id, 'code', v_code, 'academy_id', v_ac,
      'academy_name', a.academy_name, 'teacher_code', v_tc, 'join_code', v_jc,
      'words', v_words, 'rewards', v_rewards, 'settings', v_settings);

  exception when others then
    -- 이 블록에서 만든 것(학원·시크릿·단어·보상·설정)은 전부 롤백됩니다. 신청 행에 실패 기록만 남깁니다.
    update public.mw_onboarding_applications
       set status = 'failed', error_step = v_step, error_message = left(sqlerrm, 300), updated_at = now()
     where id = a.id;
    perform mw_log('onboarding_approve_failed', null,
      jsonb_build_object('application', a.id, 'step', v_step, 'error', left(sqlerrm, 300)));
    return jsonb_build_object('ok', false, 'step', v_step, 'error', sqlerrm);
  end;
end $$;

-- 신청 거절 (본사 원장)
create or replace function mw_ops_onboarding_reject(p_id uuid) returns jsonb
language plpgsql security definer set search_path = public as $$
declare a public.mw_onboarding_applications;
begin
  if not mw_is_owner() then raise exception '본사 원장 계정에서만 신청을 처리할 수 있습니다.'; end if;
  select * into a from public.mw_onboarding_applications where id = p_id for update;
  if not found then raise exception '신청을 찾을 수 없습니다.'; end if;
  if a.status = 'approved' then raise exception '이미 승인한 신청은 거절할 수 없습니다.'; end if;
  update public.mw_onboarding_applications
     set status = 'rejected', decided_at = now(), decided_by = auth.uid(), updated_at = now()
   where id = a.id;
  perform mw_log('onboarding_reject', null, jsonb_build_object('application', a.id));
  return jsonb_build_object('ok', true);
end $$;


-- ---------------------------------------------------------------------
-- ⑨ 함수 실행 권한
--   · 공개(anon): mw_apply_inquiry · mw_join_info  (신청 폼 · 초대 링크 확인)
--   · 로그인: 위 둘 + mw_join_student · mw_join_link_get · mw_join_code_reset
--             + 본사 함수(mw_ops_*) — 본사 함수는 안에서 mw_is_owner() 로 다시 검사
--   · 내부 도우미(mw_tpl_seed_defaults · mw_new_join_code · mw_new_academy_code · mw_tpl_key): 클라이언트 호출 불가
-- ---------------------------------------------------------------------
do $$
declare f text;
begin
  foreach f in array array[
    'mw_apply_inquiry(text,text,text,int,text,text)',
    'mw_join_info(text,text)',
    'mw_join_student(text,text)',
    'mw_join_link_get()',
    'mw_join_code_reset()',
    'mw_ops_template_snapshot(text,text)',
    'mw_ops_template_get()',
    'mw_ops_template_reward_save(uuid,jsonb)',
    'mw_ops_template_reward_delete(uuid)',
    'mw_ops_template_reward_seed()',
    'mw_ops_onboarding_list()',
    'mw_ops_onboarding_approve(uuid,text)',
    'mw_ops_onboarding_reject(uuid)',
    'mw_tpl_seed_defaults(uuid)',
    'mw_new_join_code()',
    'mw_new_academy_code()',
    'mw_tpl_key()'
  ] loop
    execute format('revoke all on function %s from public', f);
    begin execute format('revoke all on function %s from anon', f); exception when others then null; end;
    begin execute format('revoke all on function %s from authenticated', f); exception when others then null; end;
  end loop;

  -- 공개(로그인 없이)
  execute 'grant execute on function mw_apply_inquiry(text,text,text,int,text,text) to anon, authenticated';
  execute 'grant execute on function mw_join_info(text,text) to anon, authenticated';
  -- 로그인 사용자
  foreach f in array array[
    'mw_join_student(text,text)',
    'mw_join_link_get()',
    'mw_join_code_reset()',
    'mw_ops_template_snapshot(text,text)',
    'mw_ops_template_get()',
    'mw_ops_template_reward_save(uuid,jsonb)',
    'mw_ops_template_reward_delete(uuid)',
    'mw_ops_template_reward_seed()',
    'mw_ops_onboarding_list()',
    'mw_ops_onboarding_approve(uuid,text)',
    'mw_ops_onboarding_reject(uuid)'
  ] loop
    execute format('grant execute on function %s to authenticated', f);
  end loop;
end $$;

-- 새 함수가 앱에 바로 보이도록 API 캐시를 새로 읽게 합니다(다시 실행해도 안전)
notify pgrst, 'reload schema';
