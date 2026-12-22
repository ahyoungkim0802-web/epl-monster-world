-- =====================================================================
-- MONSTER WORLD · 에이콘(aicon) 보상 상점 · '칭찬모아 모델' 마이그레이션
--   본사 마스터 키 1개(Edge Function 시크릿 AICON_API_KEY) + 학원별 예치금 차감 방식
--   · 본사(본사 학원 원장 = mw_is_owner)가 학원별 예치금을 충전/조회/조정
--   · 각 학원은 자기 예치금 한도 안에서 학생에게 에이콘 쿠폰(기프티콘)을 발송
--   · 학생 교환 포인트 · XP · 몬스터 레벨/진화 · ⭐ 칭찬 포인트는 기존과 그대로
-- 대상: schema.sql → migration_saas_v1.sql → migration_gifticon_shop.sql
--       → migration_onboarding_admin.sql 뒤에 실행 (한 번에)
-- 작성: 2026-12-22
--
-- 적용 방법
--   1) Supabase 대시보드 → SQL Editor → 이 파일 전체를 붙여 넣고 실행 (한 번에)
--   2) 여러 번 실행해도 안전합니다(idempotent).
--   3) 맨 끝에서 API 캐시를 새로 읽습니다(notify pgrst).
--   4) Edge Function aicon-send 를 배포하고 시크릿 AICON_API_KEY 를 넣습니다 —
--      supabase/functions/aicon-send/index.ts · README.md 참고
--   ※ schema.sql 을 다시 실행하면 mw_reward_shop · mw_reward_admin · mw_reward_item_save ·
--     mw_update_reward_order · mw_redeem_reward 가 옛 버전으로 돌아갑니다.
--     그 뒤에는 migration_saas_v1 → migration_gifticon_shop → migration_onboarding_admin → 이 파일 순서로 다시 실행하세요.
--
-- 이 파일이 만드는 것
--   ① mw_aicon_settings         본사 에이콘 발송 설정(사용 여부 · 발송 방식 · 발신자명) — 키는 저장하지 않음(시크릿 전용)
--   ② mw_academy_credits        학원별 예치금 잔액(충전·사용 누계)
--   ③ mw_credit_ledger          예치금 원장(+ 충전/환불 · − 차감/조정)
--   ④ mw_reward_items           + aicon_coupon_id · aicon_coupon_name · aicon_price · aicon_purchase_price, reward_type 'aicon'
--   ⑤ mw_reward_orders          + aicon_* 발급 정보 · deposit_charged · deposit_status, status 'processing' 추가
--   ⑥ 함수(학생)   mw_reward_shop · mw_redeem_reward            — aicon 상품 교환(예치금 부족 시 교환 불가)
--   ⑦ 함수(선생님) mw_reward_admin · mw_reward_item_save · mw_update_reward_order — aicon 상품 · 주문 처리(취소 시 예치금 환불)
--   ⑧ 함수(본사)   mw_credit_owner_list · mw_credit_owner_adjust · mw_aicon_settings_get · mw_aicon_settings_save
--   ⑨ 함수(서버 전용 · service_role) mw_aicon_credit_take · mw_aicon_credit_refund — Edge Function 이 원자적으로 호출
--
-- 예치금 차감 규칙 (Edge Function aicon-send)
--   · 라이브 키(live_sk_)로 발송할 때만 차감합니다. 테스트 키(test_sk_)는 실제 결제가 없으므로 예치금을 움직이지 않습니다(deposit_status='test').
--   · 차감은 mw_aicon_credit_take 안에서 주문 행을 잠그고(for update) 잔액 확인과 차감을 한 트랜잭션으로 처리합니다.
--     잔액이 모자라면 차감하지 않고 ok=false 를 돌려줍니다.
--   · 에이콘 응답이 실패(4xx·5xx)하거나 나중에 발송 실패(message.status=FAILED)로 확인되면 mw_aicon_credit_refund 가 차감액을 되돌립니다.
--     같은 주문의 차감·환불 합계는 0 또는 −차감액만 될 수 있어(주문 행 잠금 + 합계 검사) 두 번 차감/환불되지 않습니다. 실패 후 다시 발송하면 새로 차감합니다.
--   · 예치금 잔액은 0 아래로 내려가지 않습니다(check).
--
-- 학원 격리
--   · 예치금 · 설정 테이블은 정책 없음(서버 함수로만). 학원은 자기 학원 예치금 잔액만 mw_reward_admin 으로 봅니다.
--   · 본사 함수는 모두 mw_is_owner() 를 다시 검사합니다.
--   · Edge Function 은 service_role 로만 mw_aicon_credit_take/refund 를 부를 수 있습니다(authenticated·anon 권한 없음).
-- =====================================================================


-- ---------------------------------------------------------------------
-- ① 본사 에이콘 설정 (비밀값 없음 — API 키는 Edge Function 시크릿 AICON_API_KEY 전용)
-- ---------------------------------------------------------------------
create table if not exists public.mw_aicon_settings (
  id          int primary key default 1 check (id = 1),
  is_enabled  boolean not null default true,                                -- 발송 사용(본사가 끄면 모든 학원 발송 중지)
  send_mode   text not null default 'alimtalk' check (send_mode in ('alimtalk','text')),  -- alimtalk=카카오 알림톡(실패 시 대체 문자) · text=문자(LMS)
  sender_name text not null default '몬스터월드',                          -- 알림톡 #{발신자명}
  updated_by  uuid,
  updated_at  timestamptz not null default now()
);
insert into public.mw_aicon_settings(id) values (1) on conflict (id) do nothing;

-- ---------------------------------------------------------------------
-- ② 학원별 예치금 잔액
-- ---------------------------------------------------------------------
create table if not exists public.mw_academy_credits (
  academy_id    uuid primary key references public.mw_academies(id) on delete cascade,
  balance       int not null default 0 check (balance >= 0),   -- 예치금 잔액(원)
  total_charged int not null default 0,                         -- 누적 충전(원)
  total_used    int not null default 0,                         -- 누적 사용(원, 환불 반영)
  updated_by    uuid,
  updated_at    timestamptz not null default now()
);

-- ---------------------------------------------------------------------
-- ③ 예치금 원장 (+ 충전/환불 · − 차감/조정)
-- ---------------------------------------------------------------------
create table if not exists public.mw_credit_ledger (
  id          uuid primary key default gen_random_uuid(),
  academy_id  uuid not null references public.mw_academies(id) on delete cascade,
  amount      int  not null check (amount <> 0),                -- + 충전·환불, − 차감·조정
  kind        text not null check (kind in ('charge','deduct','refund','adjust')),
  order_id    uuid references public.mw_reward_orders(id) on delete set null,
  note        text not null default '',
  created_by  uuid,
  created_at  timestamptz not null default now()
);
create index if not exists mw_credit_ledger_academy on public.mw_credit_ledger(academy_id, created_at desc);
create index if not exists mw_credit_ledger_order on public.mw_credit_ledger(order_id);

-- ---------------------------------------------------------------------
-- ④⑤ 보상 상품 · 주문에 에이콘 정보 추가
-- ---------------------------------------------------------------------
alter table public.mw_reward_items add column if not exists aicon_coupon_id      text;                   -- cpn_... (에이콘 쿠폰 식별자)
alter table public.mw_reward_items add column if not exists aicon_coupon_name    text not null default '';
alter table public.mw_reward_items add column if not exists aicon_price          int;                    -- 액면가(원)
alter table public.mw_reward_items add column if not exists aicon_purchase_price int;                    -- 실구매가(원) — 예치금 차감액
alter table public.mw_reward_items add column if not exists aicon_image_url      text;                   -- 쿠폰 사진 주소(https) — 학생 상점에 표시
alter table public.mw_reward_items drop constraint if exists mw_reward_items_aicon_price_check;
alter table public.mw_reward_items add constraint mw_reward_items_aicon_price_check
  check (aicon_price is null or (aicon_price >= 0 and aicon_price <= 10000000));
alter table public.mw_reward_items drop constraint if exists mw_reward_items_aicon_purchase_price_check;
alter table public.mw_reward_items add constraint mw_reward_items_aicon_purchase_price_check
  check (aicon_purchase_price is null or (aicon_purchase_price >= 0 and aicon_purchase_price <= 10000000));
alter table public.mw_reward_items drop constraint if exists mw_reward_items_reward_type_check;
alter table public.mw_reward_items add constraint mw_reward_items_reward_type_check
  check (reward_type in ('custom','giftishow','aicon'));

alter table public.mw_reward_orders add column if not exists aicon_coupon_id      text;
alter table public.mw_reward_orders add column if not exists aicon_coupon_name    text;
alter table public.mw_reward_orders add column if not exists aicon_price          int;
alter table public.mw_reward_orders add column if not exists aicon_purchase_price int;
alter table public.mw_reward_orders add column if not exists aicon_issuance_id    text;                  -- iss_... 발급 식별자
alter table public.mw_reward_orders add column if not exists aicon_order_number   text;                  -- 고객 응대용 주문번호(12자리)
alter table public.mw_reward_orders add column if not exists aicon_coupon_status  text;                  -- PENDING · ISSUED · USED · CANCELED · ...
alter table public.mw_reward_orders add column if not exists aicon_message_status text;                  -- PENDING · REQUESTED · SENT · FAILED · RESENT
alter table public.mw_reward_orders add column if not exists aicon_view_url       text;                  -- 쿠폰 확인 페이지 링크
alter table public.mw_reward_orders add column if not exists deposit_charged      int not null default 0; -- 이 주문에서 차감한 예치금(원)
alter table public.mw_reward_orders add column if not exists deposit_status       text not null default 'none';
alter table public.mw_reward_orders drop constraint if exists mw_reward_orders_deposit_status_check;
alter table public.mw_reward_orders add constraint mw_reward_orders_deposit_status_check
  check (deposit_status in ('none','charged','refunded','test'));
alter table public.mw_reward_orders drop constraint if exists mw_reward_orders_reward_type_check;
alter table public.mw_reward_orders add constraint mw_reward_orders_reward_type_check
  check (reward_type in ('custom','giftishow','aicon'));
alter table public.mw_reward_orders drop constraint if exists mw_reward_orders_status_check;
alter table public.mw_reward_orders add constraint mw_reward_orders_status_check
  check (status in ('pending','processing','fulfilled','failed','cancelled'));

-- ---------------------------------------------------------------------
-- RLS · 권한 (새 테이블은 정책 없음 = 서버 함수로만)
-- ---------------------------------------------------------------------
alter table public.mw_aicon_settings    enable row level security;
alter table public.mw_academy_credits   enable row level security;
alter table public.mw_credit_ledger     enable row level security;

revoke all on table public.mw_aicon_settings  from public, anon, authenticated;
revoke all on table public.mw_academy_credits from public, anon, authenticated;
revoke all on table public.mw_credit_ledger   from public, anon, authenticated;


-- ---------------------------------------------------------------------
-- 내부 도우미 — 예치금 잔액
-- ---------------------------------------------------------------------
create or replace function mw_credit_balance(p_academy uuid) returns int
language sql stable security definer set search_path = public as $$
  select coalesce((select balance from public.mw_academy_credits where academy_id = p_academy), 0);
$$;

-- 본사 학원(is_owner)은 예치금 없이 에이콘 크레딧만으로 발송합니다(잔액 확인·차감 없음).
create or replace function mw_credit_exempt(p_academy uuid) returns boolean
language sql stable security definer set search_path = public as $$
  select coalesce((select is_owner from public.mw_academies where id = p_academy), false);
$$;


-- ---------------------------------------------------------------------
-- ⑨ 서버 전용(service_role) — Edge Function aicon-send 가 부르는 예치금 차감 · 환불
--    · 주문 행을 for update 로 잠그고 차감·환불을 한 트랜잭션으로 처리합니다.
--    · 차감·환불 합계(주문별)로 중복을 막습니다: 잔액(합계)이 −금액이면 이미 차감된 주문 → 다시 차감하지 않습니다.
-- ---------------------------------------------------------------------
create or replace function mw_aicon_credit_take(p_academy uuid, p_amount int, p_order uuid, p_note text default '')
returns jsonb
language plpgsql security definer set search_path = public as $$
declare v_net int; v_bal int; v_o public.mw_reward_orders;
begin
  if p_academy is null or p_order is null then raise exception '학원·주문 정보가 필요합니다.'; end if;
  if p_amount is null or p_amount < 0 then raise exception '차감 금액이 올바르지 않습니다.'; end if;

  select * into v_o from public.mw_reward_orders where id = p_order and academy_id = p_academy for update;
  if not found then raise exception '주문을 찾을 수 없습니다.'; end if;

  select coalesce(sum(amount), 0) into v_net from public.mw_credit_ledger
   where order_id = p_order and kind in ('deduct','refund');
  if v_net < 0 then   -- 이미 차감된 주문 (환불 전)
    return jsonb_build_object('ok', true, 'already', true, 'charged', 0, 'balance', mw_credit_balance(p_academy));
  end if;

  if p_amount = 0 or mw_credit_exempt(p_academy) then   -- 0원 쿠폰 또는 본사 학원: 예치금을 움직이지 않음
    update public.mw_reward_orders set deposit_charged = 0, deposit_status = 'charged', updated_at = now() where id = p_order;
    return jsonb_build_object('ok', true, 'charged', 0, 'balance', mw_credit_balance(p_academy));
  end if;

  insert into public.mw_academy_credits(academy_id) values (p_academy) on conflict (academy_id) do nothing;
  select balance into v_bal from public.mw_academy_credits where academy_id = p_academy for update;
  if v_bal < p_amount then
    return jsonb_build_object('ok', false, 'code', 'INSUFFICIENT_DEPOSIT', 'balance', v_bal, 'need', p_amount);
  end if;

  update public.mw_academy_credits
     set balance = balance - p_amount, total_used = total_used + p_amount, updated_at = now(), updated_by = auth.uid()
   where academy_id = p_academy;

  insert into public.mw_credit_ledger(academy_id, amount, kind, order_id, note, created_by)
  values (p_academy, -p_amount, 'deduct', p_order, left(coalesce(p_note, ''), 200), auth.uid());

  update public.mw_reward_orders
     set deposit_charged = p_amount, deposit_status = 'charged', updated_at = now()
   where id = p_order;

  return jsonb_build_object('ok', true, 'charged', p_amount, 'balance', v_bal - p_amount);
end $$;

create or replace function mw_aicon_credit_refund(p_academy uuid, p_order uuid, p_note text default '')
returns jsonb
language plpgsql security definer set search_path = public as $$
declare v_net int; v_amt int; v_bal int;
begin
  if p_academy is null or p_order is null then raise exception '학원·주문 정보가 필요합니다.'; end if;
  perform 1 from public.mw_reward_orders where id = p_order and academy_id = p_academy for update;
  if not found then raise exception '주문을 찾을 수 없습니다.'; end if;

  select coalesce(sum(amount), 0) into v_net from public.mw_credit_ledger
   where order_id = p_order and kind in ('deduct','refund');
  if v_net >= 0 then   -- 차감된 적이 없거나 이미 환불됨
    return jsonb_build_object('ok', true, 'refunded', 0, 'balance', mw_credit_balance(p_academy));
  end if;

  v_amt := -v_net;
  insert into public.mw_academy_credits(academy_id) values (p_academy) on conflict (academy_id) do nothing;
  update public.mw_academy_credits
     set balance = balance + v_amt, total_used = greatest(0, total_used - v_amt), updated_at = now(), updated_by = auth.uid()
   where academy_id = p_academy
   returning balance into v_bal;

  insert into public.mw_credit_ledger(academy_id, amount, kind, order_id, note, created_by)
  values (p_academy, v_amt, 'refund', p_order, left(coalesce(p_note, ''), 200), auth.uid());

  update public.mw_reward_orders set deposit_status = 'refunded', updated_at = now() where id = p_order;

  return jsonb_build_object('ok', true, 'refunded', v_amt, 'balance', v_bal);
end $$;


-- ---------------------------------------------------------------------
-- ⑧ 본사(본사 학원 원장 = mw_is_owner) 함수 — 예치금 충전/조회 · 에이콘 설정
-- ---------------------------------------------------------------------
-- 선생님: 에이콘 발송 설정 보기(비밀값 없음)
create or replace function mw_aicon_settings_get() returns jsonb
language plpgsql stable security definer set search_path = public as $$
declare s public.mw_aicon_settings;
begin
  perform mw_need_teacher();
  select * into s from public.mw_aicon_settings where id = 1;
  return jsonb_build_object('is_enabled', coalesce(s.is_enabled, true), 'send_mode', coalesce(s.send_mode, 'alimtalk'),
                            'sender_name', coalesce(s.sender_name, '몬스터월드'), 'updated_at', s.updated_at);
end $$;

-- 본사: 에이콘 발송 설정 저장 (사용 여부 · 발송 방식 · 발신자명 — API 키는 여기 저장하지 않음)
create or replace function mw_aicon_settings_save(p_data jsonb) returns jsonb
language plpgsql security definer set search_path = public as $$
declare d jsonb := coalesce(p_data, '{}'::jsonb); s public.mw_aicon_settings; v_mode text; v_name text; v_on boolean;
begin
  if not mw_is_owner() then raise exception '본사 원장 계정에서만 에이콘 설정을 바꿀 수 있습니다.'; end if;
  if jsonb_typeof(d) <> 'object' or exists (
       select 1 from jsonb_object_keys(d) k where k not in ('is_enabled','send_mode','sender_name')) then
    raise exception '저장할 수 없는 항목이 있습니다.';
  end if;
  select * into s from public.mw_aicon_settings where id = 1;
  if d ? 'is_enabled' and jsonb_typeof(d -> 'is_enabled') <> 'boolean' then raise exception '사용 여부가 올바르지 않습니다.'; end if;
  v_on := case when d ? 'is_enabled' then (d ->> 'is_enabled')::boolean else coalesce(s.is_enabled, true) end;
  v_mode := coalesce(case when d ? 'send_mode' then d ->> 'send_mode' else s.send_mode end, 'alimtalk');
  if v_mode not in ('alimtalk', 'text') then raise exception '발송 방식이 올바르지 않습니다.'; end if;
  v_name := btrim(coalesce(case when d ? 'sender_name' then d ->> 'sender_name' else s.sender_name end, '몬스터월드'));
  if char_length(v_name) not between 1 and 40 then raise exception '발신자명은 1~40자로 입력해 주세요.'; end if;

  insert into public.mw_aicon_settings(id) values (1) on conflict (id) do nothing;
  update public.mw_aicon_settings set is_enabled = v_on, send_mode = v_mode, sender_name = v_name,
         updated_by = auth.uid(), updated_at = now() where id = 1;
  perform mw_log('aicon_settings_save', null, jsonb_build_object('is_enabled', v_on, 'send_mode', v_mode, 'sender_name', v_name));
  return mw_aicon_settings_get();
end $$;

-- 본사: 학원별 예치금 현황 + 최근 원장 100건 + 에이콘 설정
create or replace function mw_credit_owner_list() returns jsonb
language plpgsql stable security definer set search_path = public as $$
begin
  if not mw_is_owner() then raise exception '본사 원장 계정에서만 예치금을 볼 수 있습니다.'; end if;
  return jsonb_build_object(
    'settings', (select jsonb_build_object('is_enabled', s.is_enabled, 'send_mode', s.send_mode, 'sender_name', s.sender_name, 'updated_at', s.updated_at)
                   from public.mw_aicon_settings s where s.id = 1),
    'academies', coalesce((
      select jsonb_agg(jsonb_build_object(
          'id', a.id, 'code', a.code, 'name', a.name, 'active', a.active, 'is_owner', a.is_owner,
          'balance', coalesce(c.balance, 0), 'total_charged', coalesce(c.total_charged, 0),
          'total_used', coalesce(c.total_used, 0), 'updated_at', c.updated_at)
        order by a.is_owner desc, a.code)
        from public.mw_academies a
        left join public.mw_academy_credits c on c.academy_id = a.id), '[]'::jsonb),
    'ledger', coalesce((
      select jsonb_agg(jsonb_build_object(
          'id', l.id, 'academy_id', l.academy_id, 'academy_code', a.code, 'academy_name', a.name,
          'amount', l.amount, 'kind', l.kind, 'order_id', l.order_id, 'note', l.note, 'created_at', l.created_at)
        order by l.created_at desc)
        from (select * from public.mw_credit_ledger order by created_at desc limit 100) l
        join public.mw_academies a on a.id = l.academy_id), '[]'::jsonb)
  );
end $$;

-- 본사: 학원 예치금 충전(+)/차감 조정(−) — 한 트랜잭션으로 원장 기록 + 잔액 반영
create or replace function mw_credit_owner_adjust(p_academy uuid, p_amount int, p_note text default '') returns jsonb
language plpgsql security definer set search_path = public as $$
declare v_bal int; v_kind text; v_note text := btrim(coalesce(p_note, ''));
begin
  if not mw_is_owner() then raise exception '본사 원장 계정에서만 예치금을 충전할 수 있습니다.'; end if;
  if p_academy is null or not exists (select 1 from public.mw_academies where id = p_academy) then
    raise exception '학원을 찾을 수 없습니다.';
  end if;
  if p_amount is null or p_amount = 0 or abs(p_amount) > 10000000 then
    raise exception '충전·조정 금액은 0이 아닌 10,000,000원 이하로 입력해 주세요.';
  end if;
  if char_length(v_note) > 200 then raise exception '메모는 200자까지 입력할 수 있습니다.'; end if;

  v_kind := case when p_amount > 0 then 'charge' else 'adjust' end;
  insert into public.mw_academy_credits(academy_id) values (p_academy) on conflict (academy_id) do nothing;
  select balance into v_bal from public.mw_academy_credits where academy_id = p_academy for update;
  if v_bal + p_amount < 0 then
    raise exception '예치금 잔액(%)보다 많이 차감할 수 없습니다.', v_bal;
  end if;

  update public.mw_academy_credits
     set balance = balance + p_amount,
         total_charged = total_charged + case when p_amount > 0 then p_amount else 0 end,
         updated_at = now(), updated_by = auth.uid()
   where academy_id = p_academy
   returning balance into v_bal;

  insert into public.mw_credit_ledger(academy_id, amount, kind, note, created_by)
  values (p_academy, p_amount, v_kind, coalesce(nullif(v_note, ''), case when p_amount > 0 then '본사 충전' else '본사 조정' end), auth.uid());

  perform mw_log('credit_' || v_kind, null, jsonb_build_object('academy', p_academy, 'amount', p_amount, 'balance', v_bal));
  return jsonb_build_object('ok', true, 'academy_id', p_academy, 'amount', p_amount, 'balance', v_bal);
end $$;


-- ---------------------------------------------------------------------
-- ⑥ 학생 함수 — 보상 상점(에이콘 상품 포함) · 교환
-- ---------------------------------------------------------------------
create or replace function mw_reward_shop() returns jsonb
language plpgsql stable security definer set search_path = public as $$
declare v_uid uuid := auth.uid(); v_ac uuid := mw_my_academy();
begin
  if not mw_student_ok() then raise exception '승인된 학생 계정이 아닙니다.'; end if;
  return jsonb_build_object(
    'balance', mw_reward_balance(v_uid),
    'items', coalesce((
      select jsonb_agg(jsonb_build_object(
          'id', i.id, 'title', i.title, 'description', i.description, 'cost_points', i.cost_points,
          'reward_type', i.reward_type, 'giftishow_goods_code', i.giftishow_goods_code,
          'aicon_coupon_id', i.aicon_coupon_id, 'aicon_coupon_name', i.aicon_coupon_name,
          'aicon_price', i.aicon_price, 'aicon_purchase_price', i.aicon_purchase_price, 'aicon_image_url', i.aicon_image_url,
          'stock', i.stock, 'sort', i.sort) order by i.sort, i.created_at)
        from public.mw_reward_items i
       where i.academy_id = v_ac and i.is_active), '[]'::jsonb),
    'orders', coalesce((
      select jsonb_agg(jsonb_build_object(
          'id', o.id, 'item_id', o.item_id, 'item_title', o.item_title, 'cost_points', o.cost_points,
          'reward_type', o.reward_type, 'status', o.status, 'recipient_phone', o.recipient_phone,
          'created_at', o.created_at, 'fulfilled_at', o.fulfilled_at) order by o.created_at desc)
        from (select * from public.mw_reward_orders
               where academy_id = v_ac and student_id = v_uid
               order by created_at desc limit 50) o), '[]'::jsonb)
  );
end $$;

-- 학생: 보상 교환(포인트 차감 · 주문 생성). 기프티쇼 · 에이콘 기프티콘 상품은 휴대폰 번호 필수.
--   에이콘 상품은 학원 예치금 잔액이 실구매가 이상일 때만 교환할 수 있습니다(발송 시점에도 다시 원자적으로 확인). 본사 학원은 확인하지 않습니다.
create or replace function mw_redeem_reward(p_item uuid, p_phone text default null) returns jsonb
language plpgsql security definer set search_path = public as $$
declare v_uid uuid := auth.uid(); v_ac uuid := mw_my_academy();
        it public.mw_reward_items; v_bal int; v_phone text; v_name text; v_order uuid;
        v_need int;
begin
  if not mw_student_ok() then raise exception '승인된 학생 계정이 아닙니다.'; end if;
  perform 1 from public.mw_profiles where id = v_uid for update;   -- 같은 학생의 동시 교환을 차례로 처리
  select * into it from public.mw_reward_items
   where id = p_item and academy_id = v_ac for update;
  if not found or not it.is_active then raise exception '지금은 교환할 수 없는 보상입니다.'; end if;
  if it.stock is not null and it.stock <= 0 then raise exception '준비된 수량이 모두 떨어졌어요.'; end if;

  v_bal := mw_reward_balance(v_uid);
  if v_bal < it.cost_points then
    raise exception '교환 포인트가 부족해요. (% / %)', v_bal, it.cost_points;
  end if;

  v_phone := nullif(btrim(coalesce(p_phone, '')), '');
  if it.reward_type in ('giftishow', 'aicon') then
    if v_phone is null or v_phone !~ '^[0-9][0-9-]{8,19}$' then
      raise exception '기프티콘을 받을 휴대폰 번호를 정확히 입력해 주세요.';
    end if;
  end if;
  if it.reward_type = 'giftishow' then
    if coalesce(it.giftishow_goods_code, '') = '' then
      raise exception '이 상품에는 기프티쇼 상품코드가 없습니다. 원장님께 알려 주세요.';
    end if;
  elsif it.reward_type = 'aicon' then
    if coalesce(it.aicon_coupon_id, '') = '' then
      raise exception '이 상품에는 에이콘 쿠폰이 연결되어 있지 않습니다. 원장님께 알려 주세요.';
    end if;
    v_need := coalesce(it.aicon_purchase_price, it.aicon_price, 0);
    if not mw_credit_exempt(v_ac) and mw_credit_balance(v_ac) < v_need then
      raise exception '학원 기프티콘 예치금이 부족해요. 선생님께 알려 주세요.';
    end if;
  else
    v_phone := null;   -- 자체 보상은 번호를 받지 않습니다
  end if;

  select coalesce(nullif(btrim(display_name), ''), login_id) into v_name
    from public.mw_profiles where id = v_uid;

  insert into public.mw_reward_orders(academy_id, student_id, student_name, item_id, item_title,
        cost_points, reward_type, recipient_phone, status,
        aicon_coupon_id, aicon_coupon_name, aicon_price, aicon_purchase_price)
  values (v_ac, v_uid, coalesce(v_name, ''), it.id, it.title, it.cost_points, it.reward_type, v_phone, 'pending',
        it.aicon_coupon_id, it.aicon_coupon_name, it.aicon_price, it.aicon_purchase_price)
  returning id into v_order;

  if it.cost_points > 0 then
    insert into public.mw_reward_ledger(academy_id, student_id, order_id, amount, kind, note)
    values (v_ac, v_uid, v_order, it.cost_points, 'spend', left(it.title, 60) || ' 교환');
  end if;

  if it.stock is not null then
    update public.mw_reward_items set stock = stock - 1, updated_at = now() where id = it.id;
  end if;

  perform mw_log('redeem_reward', v_uid,
    jsonb_build_object('order', v_order, 'item', it.id, 'cost', it.cost_points, 'type', it.reward_type));

  return jsonb_build_object('ok', true, 'order_id', v_order, 'balance', mw_reward_balance(v_uid),
    'cost_points', it.cost_points, 'item_title', it.title, 'reward_type', it.reward_type, 'status', 'pending');
end $$;


-- ---------------------------------------------------------------------
-- ⑦ 선생님 함수 — 보상 상점 관리(에이콘 정보 · 내 학원 예치금 포함)
-- ---------------------------------------------------------------------
create or replace function mw_reward_admin() returns jsonb
language plpgsql stable security definer set search_path = public as $$
declare v_ac uuid := mw_my_academy(); c public.mw_academy_credits; s public.mw_aicon_settings;
begin
  perform mw_need_teacher();
  select * into c from public.mw_academy_credits where academy_id = v_ac;
  select * into s from public.mw_aicon_settings where id = 1;
  return jsonb_build_object(
    'can_manage', mw_is_admin(),
    'giftishow', mw_giftishow_summary(v_ac),
    'credit', jsonb_build_object('balance', coalesce(c.balance, 0), 'total_charged', coalesce(c.total_charged, 0),
                                 'total_used', coalesce(c.total_used, 0), 'updated_at', c.updated_at,
                                 'exempt', mw_credit_exempt(v_ac)),
    'aicon', jsonb_build_object('is_enabled', coalesce(s.is_enabled, true), 'send_mode', coalesce(s.send_mode, 'alimtalk'),
                                'sender_name', coalesce(s.sender_name, '몬스터월드')),
    'items', coalesce((
      select jsonb_agg(jsonb_build_object(
          'id', i.id, 'title', i.title, 'description', i.description, 'cost_points', i.cost_points,
          'reward_type', i.reward_type, 'giftishow_goods_code', i.giftishow_goods_code,
          'aicon_coupon_id', i.aicon_coupon_id, 'aicon_coupon_name', i.aicon_coupon_name,
          'aicon_price', i.aicon_price, 'aicon_purchase_price', i.aicon_purchase_price, 'aicon_image_url', i.aicon_image_url,
          'stock', i.stock, 'is_active', i.is_active, 'seed_key', i.seed_key, 'sort', i.sort,
          'created_at', i.created_at) order by i.sort, i.created_at)
        from public.mw_reward_items i where i.academy_id = v_ac), '[]'::jsonb),
    'orders', coalesce((
      select jsonb_agg(jsonb_build_object(
          'id', o.id, 'student_id', o.student_id, 'student_name', o.student_name,
          'item_id', o.item_id, 'item_title', o.item_title, 'cost_points', o.cost_points,
          'reward_type', o.reward_type, 'recipient_phone', o.recipient_phone, 'status', o.status,
          'giftishow_tr_id', o.giftishow_tr_id, 'error_message', o.error_message,
          'aicon_coupon_id', o.aicon_coupon_id, 'aicon_coupon_name', o.aicon_coupon_name,
          'aicon_price', o.aicon_price, 'aicon_purchase_price', o.aicon_purchase_price,
          'aicon_issuance_id', o.aicon_issuance_id, 'aicon_order_number', o.aicon_order_number,
          'aicon_coupon_status', o.aicon_coupon_status, 'aicon_message_status', o.aicon_message_status,
          'aicon_view_url', o.aicon_view_url, 'deposit_charged', o.deposit_charged, 'deposit_status', o.deposit_status,
          'created_at', o.created_at, 'fulfilled_at', o.fulfilled_at) order by o.created_at desc)
        from (select * from public.mw_reward_orders
               where academy_id = v_ac order by created_at desc limit 200) o), '[]'::jsonb)
  );
end $$;

-- 선생님: 보상 상품 추가/수정 — reward_type 'aicon' + 에이콘 쿠폰 필드 지원
create or replace function mw_reward_item_save(p_id uuid, p_data jsonb) returns jsonb
language plpgsql security definer set search_path = public as $$
declare v_ac uuid := mw_my_academy(); d jsonb := coalesce(p_data, '{}'::jsonb);
        it public.mw_reward_items; v_id uuid;
        v_title text; v_desc text; v_cost int; v_type text; v_code text;
        v_coupon text; v_cname text; v_aprice int; v_pprice int; v_img text;
        v_stock int; v_active boolean; v_sort int;
begin
  perform mw_need_teacher();
  if jsonb_typeof(d) <> 'object' or exists (
       select 1 from jsonb_object_keys(d) k
        where k not in ('title','description','cost_points','reward_type','giftishow_goods_code',
                        'aicon_coupon_id','aicon_coupon_name','aicon_price','aicon_purchase_price','aicon_image_url',
                        'stock','is_active','sort')) then
    raise exception '고칠 수 없는 항목이 있습니다.';
  end if;
  if p_id is not null then
    select * into it from public.mw_reward_items where id = p_id and academy_id = v_ac for update;
    if not found then raise exception '보상 상품을 찾을 수 없습니다.'; end if;
  end if;

  v_title := btrim(coalesce(case when d ? 'title' then d ->> 'title' else it.title end, ''));
  if char_length(v_title) not between 1 and 40 then
    raise exception '보상 이름은 1~40자로 입력해 주세요.';
  end if;

  v_desc := btrim(coalesce(case when d ? 'description' then d ->> 'description' else it.description end, ''));
  if char_length(v_desc) > 200 then raise exception '설명은 200자까지 입력할 수 있습니다.'; end if;

  if d ? 'cost_points' then
    if coalesce(d ->> 'cost_points', '') !~ '^[0-9]{1,7}$' then
      raise exception '필요 포인트는 0 이상의 숫자로 입력해 주세요.';
    end if;
    v_cost := (d ->> 'cost_points')::int;
  else
    v_cost := coalesce(it.cost_points, 0);
  end if;
  if v_cost > 1000000 then raise exception '필요 포인트는 1,000,000 이하로 입력해 주세요.'; end if;

  v_type := coalesce(case when d ? 'reward_type' then d ->> 'reward_type' else it.reward_type end, 'custom');
  if v_type not in ('custom', 'giftishow', 'aicon') then raise exception '보상 종류가 올바르지 않습니다.'; end if;

  v_code := null; v_coupon := null; v_cname := ''; v_aprice := null; v_pprice := null; v_img := null;
  if v_type = 'giftishow' then
    v_code := nullif(btrim(coalesce(case when d ? 'giftishow_goods_code' then d ->> 'giftishow_goods_code'
                                          else it.giftishow_goods_code end, '')), '');
    if v_code is null or v_code !~ '^[A-Za-z0-9_-]{3,40}$' then
      raise exception '기프티쇼 상품코드를 확인해 주세요. (영문·숫자 3~40자)';
    end if;
  elsif v_type = 'aicon' then
    v_coupon := nullif(btrim(coalesce(case when d ? 'aicon_coupon_id' then d ->> 'aicon_coupon_id'
                                            else it.aicon_coupon_id end, '')), '');
    if v_coupon is null or v_coupon !~ '^[A-Za-z0-9_-]{8,60}$' then
      raise exception '에이콘 쿠폰을 골라 주세요. (에이콘 쿠폰 목록에서 선택)';
    end if;
    v_cname := btrim(coalesce(case when d ? 'aicon_coupon_name' then d ->> 'aicon_coupon_name'
                                   else it.aicon_coupon_name end, ''));
    if char_length(v_cname) > 80 then raise exception '쿠폰 이름이 너무 깁니다.'; end if;
    if v_cname = '' then v_cname := v_title; end if;
    v_img := nullif(btrim(coalesce(case when d ? 'aicon_image_url' then d ->> 'aicon_image_url' else it.aicon_image_url end, '')), '');
    if v_img is not null and (char_length(v_img) > 1000 or v_img !~ '^https://[^[:space:]"''<>]+$') then
      raise exception '쿠폰 사진 주소가 올바르지 않습니다.';
    end if;

    if d ? 'aicon_price' then
      if coalesce(d ->> 'aicon_price', '') !~ '^[0-9]{1,8}$' then raise exception '에이콘 쿠폰 가격이 올바르지 않습니다.'; end if;
      v_aprice := (d ->> 'aicon_price')::int;
    else
      v_aprice := it.aicon_price;
    end if;
    if v_aprice is null then raise exception '에이콘 쿠폰 가격이 필요합니다. 쿠폰을 다시 골라 주세요.'; end if;

    if d ? 'aicon_purchase_price' then
      if coalesce(d ->> 'aicon_purchase_price', '') !~ '^[0-9]{1,8}$' then raise exception '에이콘 실구매가가 올바르지 않습니다.'; end if;
      v_pprice := (d ->> 'aicon_purchase_price')::int;
    else
      v_pprice := coalesce(it.aicon_purchase_price, v_aprice);
    end if;
    if v_aprice > 10000000 or v_pprice > 10000000 then raise exception '에이콘 쿠폰 가격이 너무 큽니다.'; end if;
  end if;

  if d ? 'stock' then
    if jsonb_typeof(d -> 'stock') = 'null' or coalesce(d ->> 'stock', '') = '' then
      v_stock := null;
    elsif coalesce(d ->> 'stock', '') !~ '^[0-9]{1,6}$' then
      raise exception '수량은 0 이상의 숫자로 입력하거나 비워 두세요.';
    else
      v_stock := (d ->> 'stock')::int;
    end if;
  else
    v_stock := it.stock;
  end if;

  if d ? 'is_active' then
    if jsonb_typeof(d -> 'is_active') <> 'boolean' then raise exception '판매 여부가 올바르지 않습니다.'; end if;
    v_active := (d ->> 'is_active')::boolean;
  else
    v_active := coalesce(it.is_active, true);
  end if;

  if d ? 'sort' then
    if coalesce(d ->> 'sort', '') !~ '^-?[0-9]{1,4}$' then raise exception '정렬 값이 올바르지 않습니다.'; end if;
    v_sort := (d ->> 'sort')::int;
  else
    v_sort := coalesce(it.sort, 0);
  end if;

  if p_id is null then
    insert into public.mw_reward_items(academy_id, title, description, cost_points, reward_type,
          giftishow_goods_code, aicon_coupon_id, aicon_coupon_name, aicon_price, aicon_purchase_price, aicon_image_url,
          stock, is_active, sort, created_by)
    values (v_ac, v_title, v_desc, v_cost, v_type,
          v_code, v_coupon, v_cname, v_aprice, v_pprice, v_img,
          v_stock, v_active, v_sort, auth.uid())
    returning id into v_id;
  else
    v_id := p_id;
    update public.mw_reward_items set
      title = v_title, description = v_desc, cost_points = v_cost, reward_type = v_type,
      giftishow_goods_code = v_code, aicon_coupon_id = v_coupon, aicon_coupon_name = v_cname,
      aicon_price = v_aprice, aicon_purchase_price = v_pprice, aicon_image_url = v_img,
      stock = v_stock, is_active = v_active, sort = v_sort, updated_at = now()
     where id = v_id and academy_id = v_ac;
  end if;

  perform mw_log('reward_item_save', null, jsonb_build_object('item', v_id, 'type', v_type, 'cost', v_cost, 'active', v_active));
  return (select to_jsonb(i) from public.mw_reward_items i where i.id = v_id);
end $$;

-- 선생님: 주문 처리 — 지급 완료 / 실패 표시 / 취소(포인트 환불 · 수량 복구 · 에이콘 예치금 환불)
create or replace function mw_update_reward_order(
  p_order uuid, p_status text, p_tr text default null, p_error text default null) returns jsonb
language plpgsql security definer set search_path = public as $$
declare v_ac uuid := mw_my_academy(); o public.mw_reward_orders;
begin
  perform mw_need_teacher();
  if p_status is null or p_status not in ('fulfilled', 'failed', 'cancelled') then
    raise exception '바꿀 수 없는 상태입니다.';
  end if;
  select * into o from public.mw_reward_orders where id = p_order and academy_id = v_ac for update;
  if not found then raise exception '주문을 찾을 수 없습니다.'; end if;

  if p_status = 'fulfilled' then
    if o.status not in ('pending', 'failed') then raise exception '이미 처리된 주문입니다.'; end if;
    update public.mw_reward_orders set
      status = 'fulfilled', fulfilled_at = now(), updated_at = now(),
      giftishow_tr_id = coalesce(nullif(btrim(coalesce(p_tr, '')), ''), giftishow_tr_id),
      error_message = null
     where id = o.id;
  elsif p_status = 'failed' then
    if o.status <> 'pending' then raise exception '대기 중인 주문만 실패로 바꿀 수 있습니다.'; end if;
    update public.mw_reward_orders set
      status = 'failed', error_message = left(coalesce(p_error, ''), 300), updated_at = now()
     where id = o.id;
  else
    -- 취소: 지급 완료·발송 처리 중 주문은 되돌리지 않습니다. 대기·실패만 취소하고 포인트를 되돌립니다.
    if o.status = 'cancelled' then raise exception '이미 취소된 주문입니다.'; end if;
    if o.status = 'fulfilled' then raise exception '지급 완료된 주문은 취소할 수 없습니다.'; end if;
    if o.status = 'processing' then
      raise exception '발송 처리 중인 주문입니다. 먼저 [발송 결과 확인]을 눌러 결과를 확인해 주세요.';
    end if;
    update public.mw_reward_orders set status = 'cancelled', updated_at = now() where id = o.id;
    if o.cost_points > 0 then
      insert into public.mw_reward_ledger(academy_id, student_id, order_id, amount, kind, note)
      values (o.academy_id, o.student_id, o.id, -o.cost_points, 'refund', left(o.item_title, 60) || ' 취소 환불')
      on conflict (order_id, kind) do nothing;
    end if;
    if o.item_id is not null then
      update public.mw_reward_items set stock = stock + 1, updated_at = now()
       where id = o.item_id and stock is not null;
    end if;
    -- 에이콘 예치금이 아직 차감된 상태라면 되돌립니다(이미 환불됐으면 아무 일도 하지 않음)
    if o.deposit_status = 'charged' then
      perform mw_aicon_credit_refund(o.academy_id, o.id, '주문 취소 예치금 환불');
    end if;
  end if;

  perform mw_log('reward_order_' || p_status, o.student_id,
    jsonb_build_object('order', o.id, 'cost', o.cost_points, 'from', o.status));
  return jsonb_build_object('ok', true, 'order_id', o.id, 'status', p_status,
    'balance', mw_reward_balance(o.student_id));
end $$;


-- ---------------------------------------------------------------------
-- 함수 실행 권한
--   · 클라이언트(authenticated)가 부르는 함수만 execute 부여
--   · mw_aicon_credit_take · mw_aicon_credit_refund 는 service_role(Edge Function) 전용
-- ---------------------------------------------------------------------
do $$
declare f record;
begin
  for f in
    select p.oid::regprocedure as sig, p.proname
      from pg_proc p join pg_namespace n on n.oid = p.pronamespace
     where n.nspname = 'public'
       and p.proname in ('mw_credit_balance', 'mw_credit_exempt', 'mw_aicon_credit_take', 'mw_aicon_credit_refund',
                         'mw_aicon_settings_get', 'mw_aicon_settings_save',
                         'mw_credit_owner_list', 'mw_credit_owner_adjust',
                         'mw_reward_shop', 'mw_redeem_reward', 'mw_reward_admin',
                         'mw_reward_item_save', 'mw_update_reward_order')
  loop
    execute format('revoke all on function %s from public', f.sig);
    begin execute format('revoke all on function %s from anon', f.sig); exception when others then null; end;
    begin execute format('revoke all on function %s from authenticated', f.sig); exception when others then null; end;

    if f.proname in ('mw_aicon_settings_get', 'mw_aicon_settings_save',
                     'mw_credit_owner_list', 'mw_credit_owner_adjust',
                     'mw_reward_shop', 'mw_redeem_reward', 'mw_reward_admin',
                     'mw_reward_item_save', 'mw_update_reward_order') then
      execute format('grant execute on function %s to authenticated', f.sig);
    elsif f.proname in ('mw_aicon_credit_take', 'mw_aicon_credit_refund') then
      execute format('grant execute on function %s to service_role', f.sig);
    end if;
  end loop;
end $$;

-- API 캐시 갱신
notify pgrst, 'reload schema';


-- =====================================================================
-- 적용 후 확인 (SQL Editor)
-- =====================================================================
-- 1) 새 테이블: select table_name from information_schema.tables where table_name in ('mw_aicon_settings','mw_academy_credits','mw_credit_ledger');
-- 2) 보상 종류:  select conname, pg_get_constraintdef(oid) from pg_constraint where conname in ('mw_reward_items_reward_type_check','mw_reward_orders_status_check','mw_reward_orders_deposit_status_check');
-- 3) 본사 예치금: select mw_credit_owner_list();   -- 본사 원장 세션
-- 4) 학원 충전:   select mw_credit_owner_adjust((select id from mw_academies where is_owner limit 1), 50000, '운영 테스트 충전');
-- 5) 학원 잔액:   select * from mw_reward_admin() -> 'credit';   -- 선생님 세션 · 학원별 잔액만 보임
-- 6) 에이콘 설정: select * from mw_aicon_settings_get();
-- 7) Edge Function: supabase functions deploy aicon-send --project-ref <ref>
--                   supabase secrets set AICON_API_KEY=<test_sk_ 또는 live_sk_ 키>
-- =====================================================================
