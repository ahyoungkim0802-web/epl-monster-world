-- =====================================================================
-- MONSTER WORLD · 보상 상점(Reward & Gifticon Shop) 마이그레이션
--   학원별 자체 보상(0 P) · KT 기프티쇼 비즈 API 연동(학원별 키) · 학생 교환/포인트 차감 · 원장 지급 완료/취소 환불
-- 대상: schema.sql v2.29 + migration_saas_v1.sql 이 적용된 Supabase 프로젝트
-- 작성: 2026-12-19
--
-- 적용 방법
--   1) Supabase 대시보드 → SQL Editor → 이 파일 전체를 붙여 넣고 실행 (한 번에)
--   2) 여러 번 실행해도 안전합니다(idempotent).
--   3) 맨 끝에서 API 캐시를 새로 읽습니다(notify pgrst).
--   그다음 Edge Function(giftishow-send)을 배포합니다 — supabase/functions/giftishow-send/index.ts 참고.
--
-- 이 파일이 만드는 것
--   ① mw_reward_items              학원별 보상 상품(자체 보상 / 기프티쇼 상품)
--   ② mw_reward_orders             학생의 교환·발송 기록(대기중·지급완료·실패·취소)
--   ③ mw_reward_ledger             교환 포인트 원장(+사용 / -환불) — 몬스터 XP·레벨·진화는 그대로
--   ④ mw_academy_giftishow_settings 학원별 기프티쇼 비즈 키 — 정책 없음(서버 함수로만) · 학생에게 절대 노출 안 함
--   ⑤ 함수(학생)  mw_reward_shop · mw_redeem_reward
--   ⑥ 함수(선생님) mw_reward_admin · mw_reward_item_save · mw_reward_item_delete · mw_update_reward_order
--   ⑦ 함수(원장)  mw_giftishow_get · mw_giftishow_save · mw_reward_seed_templates(0원 템플릿 3종)
--
-- 교환 포인트 규칙 (기존 포인트·레벨 체계와 섞이지 않게)
--   · 교환 포인트 = (mw_ledger 합계 − mw_xp_spend 합계) − mw_reward_ledger 합계, 0 아래로 내려가지 않음
--     = "지금까지 받은 XP 중 아직 상점에서 쓰지 않은 몫" 입니다. (mw_xp_wallet 과 같은 식)
--   · 학생이 교환하면 mw_reward_ledger 에 사용(+)만 남습니다. mw_monsters.xp · mw_ledger · mw_points(⭐ 칭찬 포인트)는
--     건드리지 않으므로 몬스터 레벨·진화와 주간 정산(칭찬모아)이 그대로 유지됩니다.
--   · 원장이 취소하면 환불(−) 행이 남아 포인트가 되돌아오고, 수량(stock)도 복구됩니다. (주문당 사용·환불 1회씩 — unique 인덱스)
--
-- 학원 격리
--   · 모든 테이블은 academy_id 로 나뉘고, 모든 함수는 academy_id 를 mw_my_academy() 로만 채웁니다.
--   · mw_reward_items / mw_reward_orders 는 내 학원(또는 자기 주문)만 select 가능한 RLS 정책만 있고, 쓰기 정책은 없습니다.
--   · mw_reward_ledger / mw_academy_giftishow_settings 는 정책 없음 → 서버 함수로만 접근합니다.
--     (기프티쇼 키는 원장(mw_is_admin)이 mw_giftishow_get 으로 끝 4자리만 마스킹된 값만 받습니다.)
-- =====================================================================


-- ---------------------------------------------------------------------
-- ① 학원별 보상 상품
-- ---------------------------------------------------------------------
create table if not exists public.mw_reward_items (
  id                    uuid primary key default gen_random_uuid(),
  academy_id            uuid not null references public.mw_academies(id) on delete cascade,
  title                 text not null,
  description           text not null default '',
  cost_points           int  not null default 0 check (cost_points between 0 and 1000000),  -- 교환 포인트(0 = 0원 자체 보상)
  reward_type           text not null default 'custom' check (reward_type in ('custom','giftishow')),
  giftishow_goods_code  text,                                                              -- 기프티쇼 비즈 상품코드 (giftishow 일 때 필수)
  stock                 int check (stock is null or stock >= 0),                          -- null = 수량 제한 없음
  is_active             boolean not null default true,
  seed_key              text,                                                              -- 기본 0원 템플릿 중복 방지 키
  sort                  int not null default 0,
  created_by            uuid references public.mw_profiles(id),
  created_at            timestamptz not null default now(),
  updated_at            timestamptz not null default now()
);
create index if not exists mw_reward_items_academy on public.mw_reward_items(academy_id, is_active);
create unique index if not exists mw_reward_items_seed_key on public.mw_reward_items(academy_id, seed_key) where seed_key is not null;

-- ---------------------------------------------------------------------
-- ② 교환·발송 기록
-- ---------------------------------------------------------------------
create table if not exists public.mw_reward_orders (
  id               uuid primary key default gen_random_uuid(),
  academy_id       uuid not null references public.mw_academies(id) on delete cascade,
  student_id       uuid not null references public.mw_profiles(id) on delete cascade,
  student_name     text not null default '',                               -- 주문 시점 이름 스냅샷
  item_id          uuid references public.mw_reward_items(id) on delete set null,
  item_title       text not null default '',                               -- 주문 시점 상품명 스냅샷
  cost_points      int  not null default 0 check (cost_points >= 0),
  reward_type      text not null default 'custom' check (reward_type in ('custom','giftishow')),
  recipient_phone  text,                                                   -- 기프티콘 받을 휴대폰 번호(자체 보상은 null)
  status           text not null default 'pending' check (status in ('pending','fulfilled','failed','cancelled')),
  giftishow_tr_id  text,                                                   -- 기프티쇼 거래번호
  error_message    text,
  created_at       timestamptz not null default now(),
  updated_at       timestamptz not null default now(),
  fulfilled_at     timestamptz
);
create index if not exists mw_reward_orders_academy on public.mw_reward_orders(academy_id, status, created_at desc);
create index if not exists mw_reward_orders_student on public.mw_reward_orders(student_id, created_at desc);

-- ---------------------------------------------------------------------
-- ③ 교환 포인트 원장 (+사용 / −환불)
-- ---------------------------------------------------------------------
create table if not exists public.mw_reward_ledger (
  id          uuid primary key default gen_random_uuid(),
  academy_id  uuid not null references public.mw_academies(id) on delete cascade,
  student_id  uuid not null references public.mw_profiles(id) on delete cascade,
  order_id    uuid not null references public.mw_reward_orders(id) on delete cascade,
  amount      int  not null check (amount <> 0),        -- + 사용, − 환불
  kind        text not null check (kind in ('spend','refund')),
  note        text not null default '',
  created_at  timestamptz not null default now()
);
-- 한 주문은 한 번만 차감되고 한 번만 환불됩니다
create unique index if not exists mw_reward_ledger_order_kind on public.mw_reward_ledger(order_id, kind);
create index if not exists mw_reward_ledger_student on public.mw_reward_ledger(student_id, created_at desc);

-- ---------------------------------------------------------------------
-- ④ 학원별 기프티쇼 비즈 연동 설정 (민감 키 · 정책 없음 = 서버 함수로만)
-- ---------------------------------------------------------------------
create table if not exists public.mw_academy_giftishow_settings (
  academy_id   uuid primary key references public.mw_academies(id) on delete cascade,
  auth_key     text not null default '',       -- 기프티쇼 비즈 API 인증키
  auth_token   text not null default '',       -- 기프티쇼 비즈 API 토큰
  user_id      text not null default '',       -- 기프티쇼 비즈 회원 ID
  callback_no  text not null default '',       -- 발신번호
  is_enabled   boolean not null default false,
  updated_by   uuid,
  updated_at   timestamptz not null default now()
);

-- ---------------------------------------------------------------------
-- ⑤ RLS · 권한
-- ---------------------------------------------------------------------
alter table public.mw_reward_items               enable row level security;
alter table public.mw_reward_orders              enable row level security;
alter table public.mw_reward_ledger              enable row level security;
alter table public.mw_academy_giftishow_settings enable row level security;

drop policy if exists mw_reward_items_read on public.mw_reward_items;
create policy mw_reward_items_read on public.mw_reward_items for select to authenticated
  using (academy_id = mw_my_academy());

drop policy if exists mw_reward_orders_read on public.mw_reward_orders;
create policy mw_reward_orders_read on public.mw_reward_orders for select to authenticated
  using (student_id = auth.uid() or mw_same(student_id));

-- insert/update/delete 정책 없음 → 클라이언트 직접 쓰기 차단 (모든 변경은 아래 RPC 로만)

revoke all on table public.mw_reward_items               from anon;
revoke all on table public.mw_reward_items               from authenticated;
revoke all on table public.mw_reward_orders              from anon;
revoke all on table public.mw_reward_orders              from authenticated;
revoke all on table public.mw_reward_ledger              from public, anon, authenticated;
revoke all on table public.mw_academy_giftishow_settings from public, anon, authenticated;
grant select on table public.mw_reward_items  to authenticated;
grant select on table public.mw_reward_orders to authenticated;


-- ---------------------------------------------------------------------
-- ⑥ 내부 도우미
-- ---------------------------------------------------------------------
-- 비밀값 힌트: 끝 4자리만 보여 줍니다. (원장 설정 화면용 — 원문은 다시 내려보내지 않음)
create or replace function mw_mask_secret(p text) returns text
language sql immutable as $$
  select case when coalesce(p, '') = '' then ''
              when length(p) <= 4 then '••••'
              else '••••' || right(p, 4) end;
$$;

-- 교환 포인트 잔액. 받은 XP(취소·차감 반영 · 배틀 포함) − 예전 XP 상점 사용분 − 보상 상점 사용분. 0 아래로는 내려가지 않음
-- 몬스터의 xp·level·stage 와 칭찬 포인트(mw_points)는 건드리지 않습니다.
create or replace function mw_reward_balance(p_student uuid) returns int
language plpgsql stable security definer set search_path = public as $$
declare v_bal int;
begin
  if auth.uid() is not null and not (p_student = auth.uid() or mw_same(p_student)) then
    raise exception '볼 수 없는 포인트입니다.';
  end if;
  select greatest(0,
      (select coalesce(sum(amount), 0) from public.mw_ledger        where student_id = p_student)
    - (select coalesce(sum(amount), 0) from public.mw_xp_spend      where student_id = p_student)
    - (select coalesce(sum(amount), 0) from public.mw_reward_ledger where student_id = p_student)
  )::int into v_bal;
  return v_bal;
end $$;

-- 기프티쇼 연동 상태 요약(비밀값 없음) — 학생·일반 선생님에게도 보내도 되는 정보만
create or replace function mw_giftishow_summary(p_academy uuid) returns jsonb
language sql stable security definer set search_path = public as $$
  select coalesce(
    (select jsonb_build_object(
       'configured', (coalesce(length(s.auth_key),0) + coalesce(length(s.auth_token),0)) > 0,
       'is_enabled', coalesce(s.is_enabled, false),
       'complete', coalesce(length(s.auth_key) > 0 and length(s.auth_token) > 0
                          and length(s.user_id) > 0 and length(s.callback_no) > 0, false),
       'missing', to_jsonb(array_remove(array[
          case when coalesce(length(s.auth_key),0)    = 0 then '인증키' end,
          case when coalesce(length(s.auth_token),0)  = 0 then '토큰' end,
          case when coalesce(length(s.user_id),0)     = 0 then '회원 ID' end,
          case when coalesce(length(s.callback_no),0) = 0 then '발신번호' end], null)))
     from public.mw_academy_giftishow_settings s where s.academy_id = p_academy),
    jsonb_build_object('configured', false, 'is_enabled', false, 'complete', false,
                       'missing', to_jsonb(array['인증키','토큰','회원 ID','발신번호'])));
$$;


-- ---------------------------------------------------------------------
-- ⑦ 학생 함수
-- ---------------------------------------------------------------------
-- 학생: 보상 상점(상품 목록 · 내 교환 포인트 · 내 교환 내역)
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

-- 학생: 보상 교환(포인트 차감 · 주문 생성). 기프티콘 상품은 휴대폰 번호 필수.
create or replace function mw_redeem_reward(p_item uuid, p_phone text default null) returns jsonb
language plpgsql security definer set search_path = public as $$
declare v_uid uuid := auth.uid(); v_ac uuid := mw_my_academy();
        it public.mw_reward_items; v_bal int; v_phone text; v_name text; v_order uuid;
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
  if it.reward_type = 'giftishow' then
    if v_phone is null or v_phone !~ '^[0-9][0-9-]{8,19}$' then
      raise exception '기프티콘을 받을 휴대폰 번호를 정확히 입력해 주세요.';
    end if;
    if coalesce(it.giftishow_goods_code, '') = '' then
      raise exception '이 상품에는 기프티쇼 상품코드가 없습니다. 원장님께 알려 주세요.';
    end if;
  else
    v_phone := null;   -- 자체 보상은 번호를 받지 않습니다
  end if;

  select coalesce(nullif(btrim(display_name), ''), login_id) into v_name
    from public.mw_profiles where id = v_uid;

  insert into public.mw_reward_orders(academy_id, student_id, student_name, item_id, item_title,
        cost_points, reward_type, recipient_phone, status)
  values (v_ac, v_uid, coalesce(v_name, ''), it.id, it.title, it.cost_points, it.reward_type, v_phone, 'pending')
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
-- ⑧ 선생님 함수 (상품 관리 · 주문 관리 · 0원 템플릿)
-- ---------------------------------------------------------------------
-- 선생님: 보상 상점 관리 화면 한 번에(상품 전체 · 주문 최근 200건 · 기프티쇼 연동 요약)
create or replace function mw_reward_admin() returns jsonb
language plpgsql stable security definer set search_path = public as $$
declare v_ac uuid := mw_my_academy();
begin
  perform mw_need_teacher();
  return jsonb_build_object(
    'can_manage', mw_is_admin(),
    'giftishow', mw_giftishow_summary(v_ac),
    'items', coalesce((
      select jsonb_agg(jsonb_build_object(
          'id', i.id, 'title', i.title, 'description', i.description, 'cost_points', i.cost_points,
          'reward_type', i.reward_type, 'giftishow_goods_code', i.giftishow_goods_code,
          'stock', i.stock, 'is_active', i.is_active, 'seed_key', i.seed_key, 'sort', i.sort,
          'created_at', i.created_at) order by i.sort, i.created_at)
        from public.mw_reward_items i where i.academy_id = v_ac), '[]'::jsonb),
    'orders', coalesce((
      select jsonb_agg(jsonb_build_object(
          'id', o.id, 'student_id', o.student_id, 'student_name', o.student_name,
          'item_id', o.item_id, 'item_title', o.item_title, 'cost_points', o.cost_points,
          'reward_type', o.reward_type, 'recipient_phone', o.recipient_phone, 'status', o.status,
          'giftishow_tr_id', o.giftishow_tr_id, 'error_message', o.error_message,
          'created_at', o.created_at, 'fulfilled_at', o.fulfilled_at) order by o.created_at desc)
        from (select * from public.mw_reward_orders
               where academy_id = v_ac order by created_at desc limit 200) o), '[]'::jsonb)
  );
end $$;

-- 선생님: 보상 상품 추가(p_id null) / 수정(들어온 항목만 바꿈 — 활성 토글도 여기로)
create or replace function mw_reward_item_save(p_id uuid, p_data jsonb) returns jsonb
language plpgsql security definer set search_path = public as $$
declare v_ac uuid := mw_my_academy(); d jsonb := coalesce(p_data, '{}'::jsonb);
        it public.mw_reward_items; v_id uuid;
        v_title text; v_desc text; v_cost int; v_type text; v_code text;
        v_stock int; v_active boolean; v_sort int;
begin
  perform mw_need_teacher();
  if jsonb_typeof(d) <> 'object' or exists (
       select 1 from jsonb_object_keys(d) k
        where k not in ('title','description','cost_points','reward_type','giftishow_goods_code','stock','is_active','sort')) then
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
  if v_type not in ('custom', 'giftishow') then raise exception '보상 종류가 올바르지 않습니다.'; end if;

  v_code := nullif(btrim(coalesce(case when d ? 'giftishow_goods_code' then d ->> 'giftishow_goods_code'
                                        else it.giftishow_goods_code end, '')), '');
  if v_type = 'giftishow' then
    if v_code is null or v_code !~ '^[A-Za-z0-9_-]{3,40}$' then
      raise exception '기프티쇼 상품코드를 확인해 주세요. (영문·숫자 3~40자)';
    end if;
  else
    v_code := null;   -- 자체 보상은 상품코드를 쓰지 않습니다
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
          giftishow_goods_code, stock, is_active, sort, created_by)
    values (v_ac, v_title, v_desc, v_cost, v_type, v_code, v_stock, v_active, v_sort, auth.uid())
    returning id into v_id;
  else
    v_id := p_id;
    update public.mw_reward_items set
      title = v_title, description = v_desc, cost_points = v_cost, reward_type = v_type,
      giftishow_goods_code = v_code, stock = v_stock, is_active = v_active, sort = v_sort, updated_at = now()
     where id = v_id and academy_id = v_ac;
  end if;

  perform mw_log('reward_item_save', null, jsonb_build_object('item', v_id, 'type', v_type, 'cost', v_cost, 'active', v_active));
  return (select to_jsonb(i) from public.mw_reward_items i where i.id = v_id);
end $$;

-- 선생님: 보상 상품 삭제 (이미 교환된 주문은 상품명·포인트 스냅샷으로 남습니다)
create or replace function mw_reward_item_delete(p_id uuid) returns jsonb
language plpgsql security definer set search_path = public as $$
declare v_ac uuid := mw_my_academy(); it public.mw_reward_items;
begin
  perform mw_need_teacher();
  select * into it from public.mw_reward_items where id = p_id and academy_id = v_ac for update;
  if not found then raise exception '보상 상품을 찾을 수 없습니다.'; end if;
  delete from public.mw_reward_items where id = it.id;
  perform mw_log('reward_item_delete', null, jsonb_build_object('item', p_id, 'title', it.title));
  return jsonb_build_object('ok', true, 'deleted', it.id);
end $$;

-- 선생님: 추천 0원 자체 보상 템플릿 3종 한 번에 불러오기 (이미 있는 키는 건너뜀)
create or replace function mw_reward_seed_templates() returns jsonb
language plpgsql security definer set search_path = public as $$
declare v_ac uuid := mw_my_academy(); n int := 0;
begin
  perform mw_need_teacher();
  insert into public.mw_reward_items(academy_id, title, description, cost_points, reward_type, seed_key, sort, created_by)
  values
    (v_ac, '숙제 1회 면제권',   '선생님께 보여 주면 숙제를 한 번 건너뛸 수 있어요.',        0, 'custom', 'tpl_hw_pass',    10, auth.uid()),
    (v_ac, '원하는 자리 선택권', '다음 수업에서 앉고 싶은 자리를 내가 고를 수 있어요.',      0, 'custom', 'tpl_seat_pick',  20, auth.uid()),
    (v_ac, '단어시험 힌트 1회',  '단어시험에서 선생님께 힌트를 한 번 받을 수 있어요.',      0, 'custom', 'tpl_vocab_hint', 30, auth.uid())
  on conflict (academy_id, seed_key) where seed_key is not null do nothing;
  get diagnostics n = row_count;
  perform mw_log('reward_seed_templates', null, jsonb_build_object('added', n));
  return jsonb_build_object('ok', true, 'added', n);
end $$;

-- 선생님: 주문 처리 — 지급 완료 / 실패 표시 / 취소(포인트 환불 · 수량 복구)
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
    -- 취소: 지급 완료는 되돌리지 않습니다(이미 나간 보상). 대기·실패만 취소하고 포인트를 되돌립니다.
    if o.status = 'cancelled' then raise exception '이미 취소된 주문입니다.'; end if;
    if o.status = 'fulfilled' then raise exception '지급 완료된 주문은 취소할 수 없습니다.'; end if;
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
  end if;

  perform mw_log('reward_order_' || p_status, o.student_id,
    jsonb_build_object('order', o.id, 'cost', o.cost_points, 'from', o.status));
  return jsonb_build_object('ok', true, 'order_id', o.id, 'status', p_status,
    'balance', mw_reward_balance(o.student_id));
end $$;


-- ---------------------------------------------------------------------
-- ⑨ 원장(관리자) 함수 — 기프티쇼 비즈 연동 설정 (민감 키)
-- ---------------------------------------------------------------------
-- 원장: 기프티쇼 설정 보기 — 키 원문은 내려보내지 않고 끝 4자리 힌트만
create or replace function mw_giftishow_get() returns jsonb
language plpgsql stable security definer set search_path = public as $$
declare v_ac uuid := mw_my_academy(); s public.mw_academy_giftishow_settings;
begin
  if not mw_is_admin() then raise exception '원장 계정에서만 기프티쇼 설정을 볼 수 있습니다.'; end if;
  select * into s from public.mw_academy_giftishow_settings where academy_id = v_ac;
  return mw_giftishow_summary(v_ac) || jsonb_build_object(
    'has_auth_key',   coalesce(length(s.auth_key), 0) > 0,
    'auth_key_hint',  mw_mask_secret(s.auth_key),
    'has_auth_token', coalesce(length(s.auth_token), 0) > 0,
    'auth_token_hint', mw_mask_secret(s.auth_token),
    'user_id',        coalesce(s.user_id, ''),
    'callback_no',    coalesce(s.callback_no, ''),
    'updated_at',     s.updated_at
  );
end $$;

-- 원장: 기프티쇼 설정 저장. 빈 인증키/토큰은 "그대로 두기"(기존 값 유지) · clear_keys=true 면 둘 다 지움
create or replace function mw_giftishow_save(p_data jsonb) returns jsonb
language plpgsql security definer set search_path = public as $$
declare v_ac uuid := mw_my_academy(); d jsonb := coalesce(p_data, '{}'::jsonb);
        v_clear boolean := false;
begin
  if not mw_is_admin() then raise exception '원장 계정에서만 기프티쇼 설정을 바꿀 수 있습니다.'; end if;
  if jsonb_typeof(d) <> 'object' or exists (
       select 1 from jsonb_object_keys(d) k
        where k not in ('auth_key','auth_token','user_id','callback_no','is_enabled','clear_keys')) then
    raise exception '저장할 수 없는 항목이 있습니다.';
  end if;
  if d ? 'clear_keys' then
    if jsonb_typeof(d -> 'clear_keys') <> 'boolean' then raise exception '지우기 값이 올바르지 않습니다.'; end if;
    v_clear := (d ->> 'clear_keys')::boolean;
  end if;
  if char_length(btrim(coalesce(d ->> 'auth_key', ''))) > 200 then raise exception '인증키가 너무 깁니다.'; end if;
  if char_length(btrim(coalesce(d ->> 'auth_token', ''))) > 2000 then raise exception '토큰이 너무 깁니다.'; end if;
  if char_length(btrim(coalesce(d ->> 'user_id', ''))) > 60 then raise exception '회원 ID가 너무 깁니다.'; end if;
  if d ? 'callback_no' and btrim(coalesce(d ->> 'callback_no', '')) <> ''
     and btrim(d ->> 'callback_no') !~ '^[0-9+\- ]{6,20}$' then
    raise exception '발신번호는 숫자로 입력해 주세요. (예: 15886474)';
  end if;
  if d ? 'is_enabled' and jsonb_typeof(d -> 'is_enabled') <> 'boolean' then
    raise exception '사용 여부가 올바르지 않습니다.';
  end if;

  insert into public.mw_academy_giftishow_settings(academy_id) values (v_ac)
  on conflict (academy_id) do nothing;

  update public.mw_academy_giftishow_settings set
    auth_key    = case when v_clear then ''
                       when btrim(coalesce(d ->> 'auth_key', '')) <> '' then btrim(d ->> 'auth_key')
                       else auth_key end,
    auth_token  = case when v_clear then ''
                       when btrim(coalesce(d ->> 'auth_token', '')) <> '' then btrim(d ->> 'auth_token')
                       else auth_token end,
    user_id     = case when d ? 'user_id' then btrim(coalesce(d ->> 'user_id', '')) else user_id end,
    callback_no = case when d ? 'callback_no' then btrim(coalesce(d ->> 'callback_no', '')) else callback_no end,
    is_enabled  = case when d ? 'is_enabled' then (d ->> 'is_enabled')::boolean else is_enabled end,
    updated_by  = auth.uid(),
    updated_at  = now()
  where academy_id = v_ac;

  -- 기록에는 비밀값을 남기지 않습니다
  perform mw_log('giftishow_save', null, jsonb_build_object(
    'is_enabled', case when d ? 'is_enabled' then (d ->> 'is_enabled')::boolean end,
    'key_changed', btrim(coalesce(d ->> 'auth_key', '')) <> '',
    'token_changed', btrim(coalesce(d ->> 'auth_token', '')) <> '',
    'cleared', v_clear));

  return mw_giftishow_get();
end $$;


-- ---------------------------------------------------------------------
-- ⑩ 함수 실행 권한
--    새 함수는 schema.sql 8절의 자동 grant 루프를 거치지 않으므로 여기서 직접 정합니다.
--    클라이언트가 부르는 함수만 authenticated 에게, 나머지 내부 도우미(mw_mask_secret·mw_giftishow_summary)는 막아 둡니다.
-- ---------------------------------------------------------------------
do $$
declare f record;
begin
  for f in
    select p.oid::regprocedure as sig, p.proname
      from pg_proc p join pg_namespace n on n.oid = p.pronamespace
     where n.nspname = 'public'
       and p.proname in ('mw_mask_secret','mw_reward_balance','mw_giftishow_summary',
                         'mw_reward_shop','mw_redeem_reward','mw_reward_admin','mw_reward_item_save',
                         'mw_reward_item_delete','mw_reward_seed_templates','mw_update_reward_order',
                         'mw_giftishow_get','mw_giftishow_save')
  loop
    execute format('revoke all on function %s from public', f.sig);
    begin execute format('revoke all on function %s from anon', f.sig); exception when others then null; end;
    begin execute format('revoke all on function %s from authenticated', f.sig); exception when others then null; end;

    if f.proname in ('mw_reward_shop','mw_redeem_reward','mw_reward_admin','mw_reward_item_save',
                     'mw_reward_item_delete','mw_reward_seed_templates','mw_update_reward_order',
                     'mw_giftishow_get','mw_giftishow_save') then
      execute format('grant execute on function %s to authenticated', f.sig);
    end if;
  end loop;
end $$;

-- API 캐시 갱신
notify pgrst, 'reload schema';


-- =====================================================================
-- 적용 후 확인 (SQL Editor)
-- =====================================================================
-- 1) 테이블:   select table_name from information_schema.tables where table_name like 'mw_reward%' or table_name = 'mw_academy_giftishow_settings';
-- 2) 학원별 상품: select a.code, count(i.*) from mw_academies a left join mw_reward_items i on i.academy_id = a.id group by a.code order by a.code;
-- 3) 주문:     select o.created_at, o.student_name, o.item_title, o.cost_points, o.status, o.recipient_phone from mw_reward_orders o order by o.created_at desc limit 20;
-- 4) 기프티쇼 설정(원장 세션): select * from mw_giftishow_get();   -- 키 원문은 나오지 않고 힌트만
-- 5) 격리:     B 학원 원장 세션에서 select * from mw_reward_admin(); → A 학원 상품·주문 0건
--              B 학원 학생 세션에서 select * from mw_reward_shop(); → A 학원 상품 0건
-- 6) Edge Function: supabase functions deploy giftishow-send --project-ref <ref>
--              (Secrets: supabase secrets set GIFTISHOW_API_CODE=0204 GIFTISHOW_DEV_YN=N)
-- =====================================================================
