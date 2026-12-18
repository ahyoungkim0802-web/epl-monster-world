-- =====================================================================
-- MONSTER WORLD · SaaS v1 마이그레이션
--   셀프 학원 개설 · 무료 체험(14일/학생 10명) · 단일 요금제(오픈 특가 월 19,000원 · 학생 200명 · 부가세 포함) · 유예 7일 · 잠금
-- 대상: schema.sql v2.29 (HEAD 725fae1) 가 이미 적용된 Supabase 프로젝트
-- 작성: 2026-12-18
--
-- 적용 방법
--   1) Supabase 대시보드 → SQL Editor → 이 파일 전체를 붙여 넣고 실행 (한 번에)
--   2) 여러 번 실행해도 안전합니다(idempotent).
--   3) 실행 후 API 캐시를 새로 읽습니다(맨 끝 notify pgrst).
--
-- ⚠ 순서 주의
--   schema.sql을 **나중에 다시 실행하면** 이 파일이 바꾼 mw_claim_teacher ·
--   mw_activate_student · mw_power 가 옛 버전으로 되돌아갑니다.
--   schema.sql을 다시 실행한 뒤에는 **반드시 이 파일을 다시 실행**하세요.
--
-- 이 파일이 하는 일
--   ① mw_academies 에 요금제·체험·유예·잠금·청구 컬럼 추가 + 기존 학원 1회 백필
--   ② 무료 체험 판정: 14일 또는 학생 10명 중 먼저 닿는 쪽 → 유예 7일 → 잠금
--   ③ 첫 선생님 자동 원장 (mw_claim_teacher)
--   ④ 셀프 학원 개설 (mw_open_academy · mw_code_available · 프리셋)
--   ⑤ 본사 운영 함수 (mw_ops_*)
--   ⑥ 원장 셀프 결제 신청 (mw_billing_request) · 상태 조회 (mw_billing_state)
--   ⑦ 학원 경계 보완 (mw_power)
--   ⑧ 함수 실행 권한
--
-- 이 파일이 하지 않는 일
--   · pg_cron 등록 (아래 ⑥-3 주석 참고 · 대시보드에서 한 번)
--   · 학원 삭제·데이터 이관 (schema.sql 원칙대로 별도 승인 후)
-- =====================================================================


-- ---------------------------------------------------------------------
-- ① 요금제 · 체험 · 유예 · 청구 컬럼
-- ---------------------------------------------------------------------
alter table mw_academies add column if not exists plan             text        not null default 'trial';
alter table mw_academies add column if not exists price_krw        int         not null default 0;     -- 월 청구액(부가세 포함 · 단일 요금제 19000)
alter table mw_academies add column if not exists trial_ends_at    timestamptz;                          -- 체험 종료 시각
alter table mw_academies add column if not exists trial_student_cap int        not null default 10;     -- 체험 정원
alter table mw_academies add column if not exists trial_limit_hit  text        not null default '';     -- time | students
alter table mw_academies add column if not exists grace_ends_at    timestamptz;                         -- 유예 종료 시각(지나면 잠금)
alter table mw_academies add column if not exists paid_until       date;                                -- 이용료를 받은 마지막 날
alter table mw_academies add column if not exists billing_status   text        not null default 'trial';
alter table mw_academies add column if not exists billing_contact  text        not null default '';     -- 원장 연락처(전화/메일)
alter table mw_academies add column if not exists requested_plan   text        not null default '';     -- 원장이 신청한 요금제
alter table mw_academies add column if not exists requested_at     timestamptz;                        -- 신청 시각
alter table mw_academies add column if not exists biz_no           text        not null default '';
alter table mw_academies add column if not exists biz_name         text        not null default '';
alter table mw_academies add column if not exists biz_owner        text        not null default '';
alter table mw_academies add column if not exists biz_addr         text        not null default '';
alter table mw_academies add column if not exists memo             text        not null default '';
alter table mw_academies add column if not exists lock_reason      text        not null default '';     -- billing | cancel | abuse
alter table mw_academies add column if not exists opened_by        uuid;                                -- 셀프 개설한 계정
alter table mw_academies add column if not exists preset           text        not null default 'epl';  -- general | epl

do $$
begin
  if not exists (select 1 from pg_constraint where conname = 'mw_academies_plan_check') then
    -- 단일 요금제: 유료 요금제는 'standard' 하나입니다.
    -- ('light' · 'pro' 는 예전 키와 본사 학원(is_owner) 표시용으로만 남겨 둡니다. 모두 같은 단일 요금제로 취급합니다.)
    alter table mw_academies add constraint mw_academies_plan_check
      check (plan in ('trial','light','standard','pro'));
  end if;
  if not exists (select 1 from pg_constraint where conname = 'mw_academies_status_check') then
    alter table mw_academies add constraint mw_academies_status_check
      check (billing_status in ('trial','active','grace','suspended','canceled'));
  end if;
  if not exists (select 1 from pg_constraint where conname = 'mw_academies_preset_check') then
    alter table mw_academies add constraint mw_academies_preset_check
      check (preset in ('general','epl'));
  end if;
end $$;

-- 새 학원의 정원 기본값 100 → 10 (체험 정원과 같게. 요금 누수 방지)
alter table mw_academies alter column max_students set default 10;

-- 요금제별 정원 한도와 월 요금(코드가 아니라 DB가 최종 판단)
-- 단일 요금제(오픈 특가): 유료 요금제는 모두 학생 200명까지 · 월 19,000원(부가세 포함)
create or replace function mw_plan_cap(p_plan text) returns int
language sql immutable as $$
  select case p_plan when 'trial' then 10 when 'light' then 200 when 'standard' then 200 when 'pro' then 200 else 10 end;
$$;

create or replace function mw_plan_price(p_plan text) returns int
language sql immutable as $$
  select case p_plan when 'light' then 19000 when 'standard' then 19000 when 'pro' then 19000 else 0 end;
$$;

-- 기존 학원 1회 백필: 이 마이그레이션 이전에 만든 학원은 자동 잠금 대상이 아닙니다.
do $$
begin
  if not exists (select 1 from mw_settings where academy_id is null and key = 'migr_saas_v1') then
    -- 본사(EPL) 학원: 과금 예외
    update mw_academies
       set plan = 'pro', billing_status = 'active', price_krw = 0,
           trial_ends_at = null, grace_ends_at = null, lock_reason = '', trial_limit_hit = ''
     where is_owner;
    -- 그 밖의 기존 학원: 이미 계약된 학원으로 보고 잠그지 않습니다(paid_until 없음 = 자동 잠금 없음).
    update mw_academies
       set plan = 'standard', billing_status = 'active', price_krw = 0,
           memo = case when memo = '' then 'v1 이전 개설 · 수동 관리' else memo end
     where not is_owner and billing_status = 'trial' and trial_ends_at is null;
    insert into mw_settings(academy_id, key, value) values (null, 'migr_saas_v1', to_jsonb(now()::text));
  end if;
end $$;


-- ---------------------------------------------------------------------
-- ② 무료 체험 · 유예 · 잠금 판정
--     trial ──(14일 경과 또는 학생 10명)──▶ grace(7일, 전 기능) ──▶ suspended
--     active ──(paid_until 경과)──▶ grace(7일) ──▶ suspended
--     is_owner(본사) 학원은 어떤 경우에도 잠기지 않습니다.
-- ---------------------------------------------------------------------
create or replace function mw_active_students(p_academy uuid) returns int
language sql stable security definer set search_path = public as $$
  select count(*)::int from mw_profiles
   where academy_id = p_academy and role = 'student' and active;
$$;

-- 현재 학원의 체험·구독 상태(화면 표시용). 상태를 바꾸지 않고 그때그때 계산합니다.
create or replace function mw_billing_state() returns jsonb
language plpgsql stable security definer set search_path = public as $$
declare a mw_academies; v_status text; v_students int; v_limit text := '';
        v_grace_end timestamptz; v_trial_left int := null; v_grace_left int := null; v_t boolean := false;
begin
  select * into a from mw_academies where id = mw_my_academy();
  if not found then return jsonb_build_object('ok', false, 'reason', 'no_academy'); end if;
  -- 청구·사업자 정보는 선생님에게만 보냅니다(학생에게는 숨김)
  v_t := exists (select 1 from mw_profiles where id = auth.uid() and role = 'teacher');

  v_students := mw_active_students(a.id);
  v_status   := a.billing_status;
  v_limit    := a.trial_limit_hit;

  if a.is_owner then
    v_status := 'owner';
  elsif v_status = 'trial' then
    if a.trial_ends_at is not null and a.trial_ends_at <= now() then
      v_status := 'grace'; v_limit := 'time';
    elsif v_students >= a.trial_student_cap then
      v_status := 'grace'; v_limit := 'students';
    end if;
  elsif v_status = 'active' and a.paid_until is not null and a.paid_until < current_date then
    v_status := 'grace';
  end if;

  if a.trial_ends_at is not null then
    v_trial_left := greatest(0, ceil(extract(epoch from (a.trial_ends_at - now())) / 86400))::int;
  end if;

  if v_status = 'grace' then
    v_grace_end := coalesce(a.grace_ends_at, greatest(coalesce(a.trial_ends_at, now()), now()) + interval '7 days');
    if v_grace_end <= now() then v_status := 'suspended'; end if;
    v_grace_left := greatest(0, ceil(extract(epoch from (v_grace_end - now())) / 86400))::int;
  end if;

  return jsonb_build_object(
    'ok', true,
    'is_owner', a.is_owner,
    'status', v_status,
    'plan', a.plan,
    'price_krw', a.price_krw,
    'active', a.active,
    'lock_reason', a.lock_reason,
    'students', v_students,
    'max_students', a.max_students,
    'trial_student_cap', a.trial_student_cap,
    'trial_days_left', v_trial_left,
    'trial_limit', v_limit,
    'grace_days_left', v_grace_left,
    'grace_ends_at', v_grace_end,
    'paid_until', a.paid_until,
    'requested_plan', case when v_t then a.requested_plan else '' end,
    'requested_at', case when v_t then a.requested_at end,
    'billing_contact', case when v_t then a.billing_contact else '' end,
    'biz_no', case when v_t then a.biz_no else '' end,
    'plan_cap', mw_plan_cap(case when v_status = 'owner' then 'pro' else a.plan end)
  );
end $$;

-- 하루 1회(pg_cron) 또는 본사가 직접 실행: 상태를 실제로 바꿉니다.
create or replace function mw_billing_tick() returns jsonb
language plpgsql security definer set search_path = public as $$
declare v_grace int := 7; n_grace int := 0; n_susp int := 0; v_n int := 0;
begin
  -- 로그인한 사용자가 부르면 본사 원장만 허용 (pg_cron 은 auth.uid() 가 없습니다)
  if auth.uid() is not null and not mw_is_owner() then
    raise exception '본사 원장 계정에서만 실행할 수 있습니다.';
  end if;

  -- 1) 체험 종료(14일 경과 또는 체험 정원 도달) → 유예
  with t as (
    select a.id, a.trial_ends_at,
           case when a.trial_ends_at is not null and a.trial_ends_at <= now() then 'time' else 'students' end as why
      from mw_academies a
     where a.billing_status = 'trial' and not a.is_owner and a.active
       and ( (a.trial_ends_at is not null and a.trial_ends_at <= now())
             or mw_active_students(a.id) >= a.trial_student_cap )
  ), u as (
    update mw_academies a
       set billing_status  = 'grace',
           trial_limit_hit = t.why,
           grace_ends_at   = greatest(coalesce(t.trial_ends_at, now()), now()) + make_interval(days => v_grace),
           memo            = case when a.memo = '' then '체험 종료 → 유예 시작' else a.memo end
      from t where a.id = t.id
    returning 1)
  select count(*) into v_n from u;
  n_grace := n_grace + v_n;

  -- 2) 유료 이용 중인데 입금일이 지났으면 유예로 (paid_until + 7일, 그날 23:59 KST까지)
  with t as (
    update mw_academies
       set billing_status = 'grace',
           grace_ends_at  = (((paid_until + make_interval(days => v_grace))::timestamp + time '23:59') at time zone 'Asia/Seoul')
     where billing_status = 'active' and not is_owner and active
       and paid_until is not null and paid_until < current_date
    returning 1)
  select count(*) into v_n from t;
  n_grace := n_grace + v_n;

  -- 3) 유예 종료 → 잠금
  with t as (
    update mw_academies
       set active = false, billing_status = 'suspended',
           lock_reason = case when lock_reason = '' then 'billing' else lock_reason end
     where billing_status = 'grace' and not is_owner and active
       and coalesce(grace_ends_at, now() - interval '1 second') <= now()
    returning 1)
  select count(*) into v_n from t;
  n_susp := n_susp + v_n;

  perform mw_log('billing_tick', null, jsonb_build_object('grace', n_grace, 'suspended', n_susp));
  return jsonb_build_object('ok', true, 'grace', n_grace, 'suspended', n_susp);
end $$;

-- ②-3. 자동 실행 등록(선택 · Supabase 대시보드 → Database → Extensions 에서 pg_cron 사용 후 1회)
--   select cron.schedule('mw-billing-tick', '10 15 * * *', $$select mw_billing_tick();$$);   -- 매일 00:10 KST
--   실행하지 않아도 화면에는 상태가 그때그때 계산되어 보입니다. 실제 잠금만 하루 늦어집니다.


-- ---------------------------------------------------------------------
-- ③ 새 학원의 첫 선생님 = 자동 원장
--    (schema.sql 922행의 1회성 update 를 함수 안으로 옮깁니다)
-- ---------------------------------------------------------------------
create or replace function mw_claim_teacher(p_code text, p_name text) returns void
language plpgsql security definer set search_path = public as $$
declare v_ac uuid := mw_my_academy(); v_no_admin boolean;
begin
  if v_ac is null or p_code is null or p_code = 'EPL-CHANGE-ME'
     or not exists (select 1 from mw_academy_secrets s join mw_academies a on a.id = s.academy_id
                     where s.academy_id = v_ac and a.active and s.teacher_code = p_code) then
    perform pg_sleep(1);
    raise exception '학원 코드 또는 선생님 코드가 올바르지 않습니다.';
  end if;
  select not exists (select 1 from mw_profiles where academy_id = v_ac and role = 'teacher' and is_admin)
    into v_no_admin;
  update mw_profiles
     set role = 'teacher', active = true,
         display_name = left(coalesce(nullif(p_name, ''), display_name), 20),
         is_admin = is_admin or v_no_admin
   where id = auth.uid();
  perform mw_log('claim_teacher', auth.uid(), jsonb_build_object('admin', v_no_admin));
end $$;

-- 학생 정원 검사: 체험 중 정원에 닿으면 결제 안내 문구로 알려 줍니다.
create or replace function mw_activate_student(p_id uuid, p_name text, p_active boolean) returns void
language plpgsql security definer set search_path = public as $$
declare a mw_academies; v_cnt int;
begin
  perform mw_need_student(p_id);
  if p_active then
    select * into a from mw_academies where id = mw_my_academy();
    select count(*) into v_cnt from mw_profiles
     where academy_id = mw_my_academy() and role = 'student' and active and id <> p_id;
    if v_cnt >= a.max_students then
      if a.billing_status = 'trial' and not a.is_owner then
        raise exception '무료 체험 정원(%명)을 모두 사용했습니다. 요금제를 시작하면 정원이 늘어납니다.', a.max_students;
      end if;
      raise exception '학생 정원(%명)을 모두 사용했습니다. 정원 추가는 운영사에 문의해 주세요.', a.max_students;
    end if;
  end if;
  update mw_profiles set active = p_active,
         display_name = left(coalesce(nullif(p_name, ''), display_name), 20),
         teacher_id = coalesce(teacher_id, auth.uid())
   where id = p_id;
  perform mw_log('activate_student', p_id, jsonb_build_object('active', p_active));
end $$;


-- ---------------------------------------------------------------------
-- ④ 셀프 학원 개설 (원장님이 혼자 5분)
--    순서: ① mw_code_available 로 코드 확인 → ② signUp(프로필 자동 생성 없이)
--          ③ 로그인된 상태에서 mw_open_academy 호출 → ④ 선생님 코드 1회 수령
-- ---------------------------------------------------------------------
-- 예약어·형식 검사(개설·코드 확인이 같은 규칙을 씁니다)
create or replace function mw_code_ok(p_code text) returns boolean
language sql immutable as $$
  select p_code ~ '^[a-z0-9]{3,12}$'
     and p_code not in ('www','api','ops','new','admin','help','legal','app','classpoint','monster','monsterworld','epl','test','demo','mail','billing','support','info');
$$;

create or replace function mw_code_available(p_code text) returns boolean
language plpgsql stable security definer set search_path = public as $$
declare v text := lower(btrim(coalesce(p_code, '')));
begin
  if not mw_code_ok(v) then return false; end if;
  return not exists (select 1 from mw_academies where code = v);
end $$;

-- 학원 프리셋: 일반 영어학원용은 AR·NELT·클래스카드 같은 EPL 전용 활동을 심지 않습니다.
create or replace function mw_apply_preset(p_academy uuid, p_preset text) returns void
language plpgsql security definer set search_path = public as $$
declare v_keys text[] := array['activity_list','activity_xp','self_report_acts','activity_labels','activity_stats','activity_stones'];
begin
  if p_preset is null or p_preset = '' or p_preset = 'epl' then
    return;   -- EPL형: schema.sql 기본값(AR·NELT 포함)을 그대로 씁니다.
  end if;
  if p_preset <> 'general' then raise exception '알 수 없는 프리셋입니다.'; end if;

  delete from mw_settings where academy_id = p_academy and key = any(v_keys);

  insert into mw_settings(academy_id, key, value) values
   (p_academy, 'activity_list',
    '["attend","late","good","bad","vocab","book_reading","book_syntax","book_grammar","book_writing","book_vocab","bookwriting","bookquiz","homework","praise","writing","challenge"]'::jsonb),
   (p_academy, 'activity_xp',
    '{"attend":50,"late":-10,"good":50,"bad":-100,"vocab":50,"reading":20,"book_reading":200,"book_syntax":200,"book_grammar":200,"book_writing":200,"book_vocab":200,"bookwriting":30,"bookquiz":30,"homework":20,"praise":100,"writing":50,"challenge":100}'::jsonb),
   (p_academy, 'self_report_acts', '["vocab","bookwriting","bookquiz","homework"]'::jsonb),
   (p_academy, 'activity_labels',
    '{"attend":"출석","late":"지각","good":"태도 Good","bad":"태도 Bad","vocab":"단어 테스트 통과","book_reading":"독해책 1권 완료","book_syntax":"구문책 1권 완료","book_grammar":"문법책 1권 완료","book_writing":"라이팅책 1권 완료","book_vocab":"단어책 1권 완료","bookwriting":"북라이팅 완료","bookquiz":"북퀴즈 통과","homework":"숙제 성실 완료","praise":"Special Praise","writing":"Writing Builder 완료","challenge":"특별 영어 챌린지","reading":"원서 읽기 완료"}'::jsonb),
   (p_academy, 'activity_stats',
    '{"vocab":"vocab","reading":"read","book_reading":"read","book_syntax":"read","book_grammar":"write","book_writing":"write","book_vocab":"vocab","writing":"write"}'::jsonb),
   (p_academy, 'activity_stones', '{}'::jsonb);
end $$;

create or replace function mw_open_academy(
  p_name text, p_code text, p_owner_name text, p_contact text, p_preset text default 'general')
returns jsonb
language plpgsql security definer set search_path = public as $$
declare v_code text := lower(btrim(coalesce(p_code, '')));
        v_uid uuid := auth.uid();
        v_id uuid; v_tc text; v_login text; v_day int; v_preset text := coalesce(nullif(btrim(p_preset), ''), 'general');
begin
  if v_uid is null then raise exception '로그인이 필요합니다.'; end if;
  if exists (select 1 from mw_profiles where id = v_uid) then
    raise exception '이미 학원에 소속된 계정입니다.'; end if;
  if not mw_code_ok(v_code) then
    raise exception '학원 코드는 영문 소문자·숫자 3~12자이며 예약어는 쓸 수 없습니다.';
  end if;
  if exists (select 1 from mw_academies where code = v_code) then
    raise exception '이미 있는 학원 코드입니다. 다른 코드로 다시 시도해 주세요.';
  end if;
  if length(btrim(coalesce(p_name, ''))) not between 1 and 40 then
    raise exception '학원 이름은 1~40자로 입력해 주세요.';
  end if;
  if v_preset not in ('general','epl') then raise exception '프리셋이 올바르지 않습니다.'; end if;

  -- 계정당 학원 1개
  if exists (select 1 from mw_academies where opened_by = v_uid) then
    raise exception '이미 만든 학원이 있습니다. 추가 학원은 운영사에 문의해 주세요.';
  end if;

  -- 하루 개설 상한(남용 완화). 집계가 실패해도 개설은 막지 않습니다.
  begin
    select count(*) into v_day from mw_academies
     where created_at > (date_trunc('day', now() at time zone 'Asia/Seoul') at time zone 'Asia/Seoul');
  exception when others then v_day := 0;
  end;
  if v_day >= 20 then raise exception '오늘 개설 요청이 많습니다. 운영사에 문의해 주세요.'; end if;

  v_tc := upper(substr(md5(random()::text || clock_timestamp()::text || v_uid::text), 1, 8));

  insert into mw_academies(code, name, plan, price_krw, max_students, billing_status,
                           trial_ends_at, trial_student_cap, billing_contact, opened_by, preset, is_owner)
  values (v_code, left(btrim(p_name), 40), 'trial', 0, 10, 'trial',
          now() + interval '14 days', 10, left(coalesce(p_contact, ''), 60), v_uid, v_preset, false)
  returning id into v_id;

  insert into mw_academy_secrets(academy_id, teacher_code) values (v_id, v_tc);

  -- 로그인 이메일 규칙: '<아이디>.<학원코드>@monsterworld.app'
  v_login := split_part(split_part((select email from auth.users where id = v_uid), '@', 1), '.', 1);

  insert into mw_profiles(id, academy_id, login_id, display_name, role, active, is_admin)
  values (v_uid, v_id, coalesce(nullif(v_login, ''), 'owner'), left(coalesce(nullif(btrim(p_owner_name), ''), '원장'), 20),
          'teacher', true, true);

  perform mw_apply_preset(v_id, v_preset);
  perform mw_log('open_academy', v_uid, jsonb_build_object('code', v_code, 'preset', v_preset));

  -- 선생님 코드는 이 응답에서 한 번만 보여 줍니다(다시 조회 불가 · 본사에서만 재발급).
  return jsonb_build_object('ok', true, 'code', v_code, 'name', left(btrim(p_name), 40),
                            'teacher_code', v_tc, 'preset', v_preset,
                            'trial_ends_at', now() + interval '14 days',
                            'trial_days', 14, 'max_students', 10);
end $$;


-- ---------------------------------------------------------------------
-- ⑤ 본사(운영자) 함수 — 모두 mw_is_owner() 검사
-- ---------------------------------------------------------------------
create or replace function mw_ops_open_academy(
  p_code text, p_name text, p_teacher_code text, p_plan text default 'trial',
  p_max_students int default null, p_contact text default null, p_trial_days int default 14,
  p_preset text default 'epl')
returns text
language plpgsql security definer set search_path = public as $$
declare v_id uuid; v_code text := lower(btrim(coalesce(p_code, ''))); v_max int;
        v_plan text := coalesce(nullif(p_plan, ''), 'trial'); v_preset text := coalesce(nullif(p_preset, ''), 'epl');
begin
  if not mw_is_owner() then raise exception '본사 원장 계정에서만 학원을 만들 수 있습니다.'; end if;
  if not mw_code_ok(v_code) then raise exception '학원 코드는 영문 소문자·숫자 3~12자이며 예약어는 쓸 수 없습니다.'; end if;
  if exists (select 1 from mw_academies where code = v_code) then raise exception '이미 있는 학원 코드입니다.'; end if;
  if length(coalesce(p_teacher_code, '')) < 6 then raise exception '선생님 코드는 6자 이상으로 정해 주세요.'; end if;
  if v_plan not in ('trial','light','standard','pro') then raise exception '요금제가 올바르지 않습니다.'; end if;
  if v_plan in ('light','pro') then v_plan := 'standard'; end if;   -- 단일 요금제
  if v_preset not in ('general','epl') then raise exception '프리셋이 올바르지 않습니다.'; end if;

  v_max := coalesce(p_max_students, mw_plan_cap(v_plan));

  insert into mw_academies(code, name, plan, price_krw, max_students, billing_status, billing_contact,
                           trial_ends_at, trial_student_cap, preset, is_owner)
  values (v_code, left(btrim(p_name), 40), v_plan, mw_plan_price(v_plan), v_max,
          case when v_plan = 'trial' then 'trial' else 'active' end, left(coalesce(p_contact, ''), 60),
          case when v_plan = 'trial' then now() + make_interval(days => greatest(1, coalesce(p_trial_days, 14))) end,
          case when v_plan = 'trial' then mw_plan_cap('trial') else mw_plan_cap(v_plan) end,
          v_preset, false)
  returning id into v_id;

  insert into mw_academy_secrets(academy_id, teacher_code) values (v_id, p_teacher_code);
  perform mw_apply_preset(v_id, v_preset);
  perform mw_log('ops_open_academy', null, jsonb_build_object('code', v_code, 'plan', v_plan, 'preset', v_preset));
  return '학원 생성 완료 · 학원 코드: ' || v_code;
end $$;

-- 콘솔: 학원 목록
drop function if exists mw_ops_list();
create or replace function mw_ops_list()
returns table(code text, name text, plan text, billing_status text, active boolean,
              students int, max_students int, trial_ends_at timestamptz, grace_ends_at timestamptz,
              paid_until date, price_krw int, contact text, requested_plan text, requested_at timestamptz,
              biz_no text, memo text, lock_reason text, preset text)
language plpgsql stable security definer set search_path = public as $$
begin
  if not mw_is_owner() then raise exception '본사 원장 계정에서만 볼 수 있습니다.'; end if;
  return query
  select a.code, a.name, a.plan, a.billing_status, a.active,
         mw_active_students(a.id), a.max_students, a.trial_ends_at, a.grace_ends_at,
         a.paid_until, a.price_krw, a.billing_contact, a.requested_plan, a.requested_at,
         a.biz_no, a.memo, a.lock_reason, a.preset
    from mw_academies a order by a.created_at;
end $$;

-- 콘솔: 요금제·정원·결제일·상태·메모·사업자 정보 변경 (바꾸지 않을 값은 null)
create or replace function mw_ops_update(
  p_code text, p_plan text default null, p_max_students int default null,
  p_paid_until date default null, p_status text default null,
  p_contact text default null, p_memo text default null,
  p_biz_no text default null, p_biz_name text default null,
  p_biz_owner text default null, p_biz_addr text default null,
  p_extend_days int default null, p_price_krw int default null)
returns void
language plpgsql security definer set search_path = public as $$
declare a mw_academies; v_plan text;
begin
  if not mw_is_owner() then raise exception '본사 원장 계정에서만 바꿀 수 있습니다.'; end if;
  select * into a from mw_academies where code = lower(btrim(coalesce(p_code, ''))) for update;
  if not found then raise exception '없는 학원 코드입니다.'; end if;
  if p_plan is not null and p_plan not in ('trial','light','standard','pro') then
    raise exception '요금제가 올바르지 않습니다.';
  end if;
  if p_status is not null and p_status not in ('trial','active','grace','suspended','canceled') then
    raise exception '상태 값이 올바르지 않습니다.';
  end if;
  v_plan := case when p_plan is not null then p_plan else a.plan end;
  if p_plan is not null and v_plan in ('light','pro') then v_plan := 'standard'; end if;   -- 단일 요금제

  update mw_academies set
    plan            = v_plan,
    price_krw       = case when p_price_krw is not null then greatest(0, p_price_krw)
                           when p_plan is not null then mw_plan_price(v_plan)
                           else price_krw end,
    max_students    = case when p_max_students is not null then least(200, greatest(1, p_max_students))
                           when p_plan is not null then mw_plan_cap(v_plan)
                           else max_students end,
    paid_until      = coalesce(p_paid_until,
                              case when p_extend_days is not null
                                   then greatest(coalesce(paid_until, current_date), current_date) + p_extend_days
                              end),
    billing_status  = coalesce(p_status, billing_status),
    billing_contact = coalesce(p_contact, billing_contact),
    memo            = coalesce(p_memo, memo),
    biz_no          = coalesce(p_biz_no, biz_no),
    biz_name        = coalesce(p_biz_name, biz_name),
    biz_owner       = coalesce(p_biz_owner, biz_owner),
    biz_addr        = coalesce(p_biz_addr, biz_addr)
  where id = a.id;

  -- 입금 확인 → 잠금 해제 · 유예 초기화
  if p_status = 'active' then
    update mw_academies
       set active = true, lock_reason = '', grace_ends_at = null, trial_limit_hit = '',
           requested_plan = '', requested_at = null
     where id = a.id;
  elsif p_status in ('suspended','canceled') then
    if a.is_owner then raise exception '본사 학원은 잠글 수 없습니다.'; end if;
    update mw_academies
       set active = false,
           lock_reason = case when p_status = 'canceled' then 'cancel'
                              when lock_reason = '' then 'billing' else lock_reason end
     where id = a.id;
  end if;

  perform mw_log('ops_update', null,
    jsonb_build_object('code', a.code, 'plan', p_plan, 'status', p_status, 'paid_until', p_paid_until));
end $$;

-- 콘솔: 즉시 잠금/해제 (남용·요청 대응)
create or replace function mw_ops_lock(p_code text, p_locked boolean, p_reason text default 'billing')
returns void
language plpgsql security definer set search_path = public as $$
declare a mw_academies;
begin
  if not mw_is_owner() then raise exception '본사 원장 계정에서만 바꿀 수 있습니다.'; end if;
  select * into a from mw_academies where code = lower(btrim(coalesce(p_code, '')));
  if not found then raise exception '없는 학원 코드입니다.'; end if;
  if a.is_owner and p_locked then raise exception '본사 학원은 잠글 수 없습니다.'; end if;
  update mw_academies
     set active = not p_locked,
         lock_reason = case when p_locked then coalesce(nullif(btrim(p_reason), ''), 'billing') else '' end,
         billing_status = case when p_locked then 'suspended'
                               when billing_status = 'suspended' then 'active'
                               else billing_status end
   where id = a.id;
  perform mw_log('ops_lock', null, jsonb_build_object('code', a.code, 'locked', p_locked, 'reason', p_reason));
end $$;

-- 콘솔: 선생님 코드 재발급(원장이 코드를 잃어버렸을 때)
create or replace function mw_ops_teacher_code(p_code text) returns text
language plpgsql security definer set search_path = public as $$
declare a mw_academies; v_tc text;
begin
  if not mw_is_owner() then raise exception '본사 원장 계정에서만 바꿀 수 있습니다.'; end if;
  select * into a from mw_academies where code = lower(btrim(coalesce(p_code, '')));
  if not found then raise exception '없는 학원 코드입니다.'; end if;
  v_tc := upper(substr(md5(random()::text || clock_timestamp()::text), 1, 8));
  insert into mw_academy_secrets(academy_id, teacher_code) values (a.id, v_tc)
  on conflict (academy_id) do update set teacher_code = excluded.teacher_code;
  perform mw_log('ops_teacher_code', null, jsonb_build_object('code', a.code));
  return v_tc;
end $$;


-- ---------------------------------------------------------------------
-- ⑥ 원장 셀프 결제 신청 (계좌이체 + 세금계산서)
--    잠긴 학원에서도 신청할 수 있어야 하므로 mw_need_teacher() 를 쓰지 않습니다.
-- ---------------------------------------------------------------------
create or replace function mw_billing_request(
  p_plan text, p_contact text default null, p_biz_no text default null,
  p_biz_name text default null, p_biz_owner text default null, p_biz_addr text default null)
returns jsonb
language plpgsql security definer set search_path = public as $$
declare a mw_academies;
begin
  if auth.uid() is null then raise exception '로그인이 필요합니다.'; end if;
  select * into a from mw_academies where id = mw_my_academy();
  if not found then raise exception '학원 정보를 찾을 수 없습니다.'; end if;
  if a.is_owner then raise exception '본사 학원은 결제 대상이 아닙니다.'; end if;
  if not exists (select 1 from mw_profiles where id = auth.uid() and role = 'teacher' and is_admin) then
    raise exception '원장 계정에서만 신청할 수 있습니다.';
  end if;
  if p_plan is null or p_plan not in ('light','standard','pro') then
    raise exception '요금제를 선택해 주세요.';
  end if;
  p_plan := 'standard';   -- 단일 요금제(오픈 특가 월 19,000원 · 학생 200명)

  update mw_academies
     set requested_plan  = p_plan,
         requested_at    = now(),
         billing_contact = left(coalesce(nullif(btrim(p_contact), ''), billing_contact), 60),
         biz_no          = left(coalesce(nullif(btrim(p_biz_no), ''), biz_no), 20),
         biz_name        = left(coalesce(nullif(btrim(p_biz_name), ''), biz_name), 60),
         biz_owner       = left(coalesce(nullif(btrim(p_biz_owner), ''), biz_owner), 20),
         biz_addr        = left(coalesce(nullif(btrim(p_biz_addr), ''), biz_addr), 120)
   where id = a.id;

  perform mw_log('billing_request', null, jsonb_build_object('plan', p_plan));
  return jsonb_build_object('ok', true, 'plan', p_plan, 'price_krw', mw_plan_price(p_plan),
                            'requested_at', now());
end $$;


-- ---------------------------------------------------------------------
-- ⑦ 학원 경계 보완 — mw_power
--    본인 또는 같은 학원 소속(선생님·같은 학원 친구 집 방문)일 때만 값을 돌려주고,
--    다른 학원 학생은 null. (친구 집 방문은 원래 같은 학원으로 제한됩니다 — mw_home_of)
-- ---------------------------------------------------------------------
create or replace function mw_power(p_student uuid) returns jsonb
language sql stable security definer set search_path = public as $$
  select case
    when auth.uid() is null then null
    when p_student = auth.uid()
      or exists (select 1 from mw_profiles s where s.id = p_student and s.academy_id = mw_my_academy())
    then (select jsonb_build_object('base', b, 'gear', g, 'total', b + g,
            'tier', case when b + g >= 280 then 'legend' when b + g >= 220 then 'diamond'
                         when b + g >= 170 then 'gold' when b + g >= 130 then 'silver' else 'bronze' end)
            from (select coalesce((select ((c ->> 'dmg_base')::int
                                            + least((c ->> 'dmg_lv_max')::int, m.level / greatest(1, (c ->> 'dmg_lv_div')::int))
                                            + case m.stage when 3 then (c ->> 'dmg_legend')::int
                                                           when 2 then (c ->> 'dmg_elite')::int else 0 end) * 10
                                     from mw_profiles p join mw_monsters m on m.id = p.active_monster,
                                          mw_battle_cfg(p.academy_id) c where p.id = p_student), 100) as b,
                         coalesce(mw_gear_power(p_student), 0) as g) q)
  end;
$$;


-- ---------------------------------------------------------------------
-- ⑧ 함수 실행 권한
--    새 함수는 schema.sql 8절의 자동 grant 루프를 거치지 않으므로 여기서 직접 정합니다.
--    (schema.sql 을 다시 실행하면 anon 권한만 사라집니다 → 이 절을 다시 실행)
-- ---------------------------------------------------------------------
do $$
declare f record;
begin
  for f in
    select p.oid::regprocedure as sig, p.proname
      from pg_proc p join pg_namespace n on n.oid = p.pronamespace
     where n.nspname = 'public'
       and p.proname in ('mw_code_ok','mw_code_available','mw_apply_preset','mw_open_academy',
                         'mw_plan_cap','mw_plan_price','mw_active_students','mw_billing_state',
                         'mw_billing_tick','mw_billing_request',
                         'mw_ops_open_academy','mw_ops_list','mw_ops_update','mw_ops_lock','mw_ops_teacher_code',
                         'mw_claim_teacher','mw_activate_student','mw_power')
  loop
    execute format('revoke all on function %s from public', f.sig);
    begin execute format('revoke all on function %s from anon', f.sig); exception when others then null; end;
    begin execute format('revoke all on function %s from authenticated', f.sig); exception when others then null; end;

    -- 클라이언트가 직접 부르는 함수(내부에서 권한을 다시 검사합니다)
    if f.proname in ('mw_code_available','mw_open_academy','mw_billing_state','mw_billing_request',
                     'mw_billing_tick','mw_ops_open_academy','mw_ops_list','mw_ops_update','mw_ops_lock',
                     'mw_ops_teacher_code','mw_claim_teacher','mw_activate_student','mw_power') then
      execute format('grant execute on function %s to authenticated', f.sig);
    end if;

    -- 가입 전(anon)에도 학원 코드 중복 확인만 허용
    if f.proname = 'mw_code_available' then
      begin execute format('grant execute on function %s to anon', f.sig); exception when others then null; end;
    end if;
  end loop;
end $$;

-- API 캐시 갱신
notify pgrst, 'reload schema';


-- =====================================================================
-- 적용 후 확인 (SQL Editor)
-- =====================================================================
-- 1) 컬럼:      select column_name, data_type from information_schema.columns where table_name='mw_academies' order by ordinal_position;
-- 2) 본사 학원: select code, name, plan, billing_status, is_owner from mw_academies order by created_at;
-- 3) 콘솔 목록: select * from mw_ops_list();          -- 본사 원장 세션에서
-- 4) 상태 점검: select mw_billing_tick();             -- 본사 원장 세션 또는 pg_cron
-- 5) 코드 확인: select mw_code_available('han1');     -- anon 세션에서도 true/false
-- 6) 자동 원장: 새 학원 개설 → 선생님 계정 만들기 → 「기준 설정」에 '선생님 계정' 카드가 보이는지
-- 7) 격리:      A학원 원장 세션에서 select mw_power('<B학원 학생 uuid>') → null
-- =====================================================================
