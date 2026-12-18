# supabase/migration_saas_v1.sql

MONSTER WORLD를 **다른 학원에 월 구독으로 파는 SaaS**로 열기 위한 1회성 DB 마이그레이션입니다.
`index.html`의 새 화면(학원 무료 체험 시작 · 체험/구독 배너 · 결제 신청)이 이 파일의 함수를 부릅니다.

## 적용 순서

1. Supabase 대시보드 → **SQL Editor**
2. `migration_saas_v1.sql` **전체를 붙여 넣고 Run** (한 번에 실행, 여러 번 돌려도 안전)
3. 끝나면 `select * from mw_ops_list();` 로 학원 목록이 보이는지 확인 (본사 원장 계정 세션에서)
4. 앱(`index.html`)을 배포하면 학원 개설 입구·체험 배너·결제 안내가 켜집니다.

> **순서 주의:** `schema.sql`을 나중에 다시 실행하면 이 파일이 바꾼
> `mw_claim_teacher` · `mw_activate_student` · `mw_power`가 옛 버전으로 돌아갑니다.
> `schema.sql`을 다시 돌린 뒤에는 **반드시 이 파일도 다시 실행**하세요.
> (재실행하면 `anon`의 학원 코드 확인 권한도 다시 붙습니다.)

## 이 파일이 만드는 것

| 구분 | 내용 |
|---|---|
| 컬럼 | `mw_academies` 에 `plan` `price_krw` `trial_ends_at` `trial_student_cap` `grace_ends_at` `paid_until` `billing_status` `billing_contact` `requested_plan` `requested_at` `biz_no/name/owner/addr` `memo` `lock_reason` `opened_by` `preset` |
| 체험·잠금 | 14일 또는 학생 10명 중 먼저 닿는 쪽 → **유예 7일** → 잠금(`active=false`). 본사(`is_owner`) 학원은 과금 예외 |
| 요금제 | 단일 요금제 `standard` — 오픈 특가 월 19,000원(부가세 포함) · 학생 200명까지 · 전 기능 (`mw_plan_price` = 19000, `mw_plan_cap` = 200) |
| 함수(원장) | `mw_open_academy` `mw_code_available` `mw_billing_state` `mw_billing_request` |
| 함수(본사) | `mw_ops_open_academy` `mw_ops_list` `mw_ops_update` `mw_ops_lock` `mw_ops_teacher_code` `mw_billing_tick` |
| 보완 | `mw_claim_teacher` 첫 선생님 자동 원장 · `mw_power` 학원 경계 검사 · `max_students` 기본값 100→10 |

## 자동 잠금(선택)

화면의 상태(체험 D-N, 유예)는 **그때그때 계산**되므로 cron 없이도 정확히 보입니다.
실제 잠금만 자동화하려면 pg_cron을 켜고 한 번 등록하세요(매일 00:10 KST).

```sql
select cron.schedule('mw-billing-tick', '10 15 * * *', $$select mw_billing_tick();$$);
```

## 확인 쿼리

```sql
-- 컬럼
select column_name, data_type from information_schema.columns
 where table_name = 'mw_academies' order by ordinal_position;
-- 학원 상태
select code, name, plan, billing_status, active, trial_ends_at, grace_ends_at, paid_until, requested_plan
  from mw_academies order by created_at;
-- 본사 콘솔
select * from mw_ops_list();
```

## 화면에서 채워야 하는 값

`index.html` 상단 `BILLING` 객체의 `contact`(문의 채널) · `bank` `account` `holder`(입금 계좌)는
비워 두면 "신청 접수 후 안내"로 표시됩니다. 실제 값이 정해지면 그 네 칸만 채우면 됩니다.

---

# supabase/os_allinone.sql — OS(EPL OS) 올인원 허브 SQL · Phase 1

EPL OS 를 몬스터월드 허브(Supabase 프로젝트 하나)에 얹어 **원장·선생님 계정 하나로 OS + 몬스터월드**를 함께 쓰게 하는 1회성 SQL 입니다.
`schema.sql` → `migration_saas_v1.sql` 을 적용한 뒤, 이 파일 전체를 SQL Editor 에서 한 번 실행하세요(여러 번 실행해도 안전).

| 구분 | 내용 |
|---|---|
| 테이블 | `os_state` (학원당 1행 · OS 상태 JSON · version 낙관적 잠금) · `os_snapshot` (학원별 일별 사본 30일) · `student_homework` 에 `academy_id` 추가(학원 격리 RLS) |
| RPC(선생님) | `os_pull()` `os_version()` `os_push(p_data, p_version, p_snapshot)` `os_snapshot_save(p_data, p_version)` `os_snapshot_list()` `os_snapshot_get(p_day)` `os_homework_upsert(p_rows)` — 모두 `security definer` · `mw_need_teacher()` · 내 학원(`mw_my_academy()`)만 |
| RPC(학생 포털 · anon) | `get_student_homework(p_token)` `set_student_homework_checks(p_token, p_checks)` — 토큰만으로 자기 행만 |
| 버킷 | `os-archive` (비공개) — `{academy_id}/…` 폴더만, `mw_is_teacher()` |
| 클라이언트 직접 쓰기 | 없음 — `os_state`·`os_snapshot`·`student_homework` 는 select 정책만(쓰기는 RPC 로만) |

- 본문 상한: `os_push` / `os_snapshot_save` 12 MB.
- 확인: `select * from os_state; select * from os_snapshot order by day desc limit 3;`

---

# supabase/migration_gifticon_shop.sql — 보상 상점(Reward & Gifticon Shop) · Phase 1

학원 원장님이 **추가 비용 없이 자체 보상(0 P: 숙제 면제권·자리 선택권 등)** 을 등록하거나
**자기 학원의 KT 기프티쇼 비즈 API 키**를 연결해 학생에게 기프티콘을 보낼 수 있는 보상 상점입니다.
`schema.sql` → `migration_saas_v1.sql` → (`os_allinone.sql`) 을 적용한 뒤, 이 파일 전체를 SQL Editor 에서 한 번 실행하세요(여러 번 실행해도 안전).

| 구분 | 내용 |
|---|---|
| 테이블 | `mw_reward_items` (학원별 보상 상품) · `mw_reward_orders` (교환·발송 기록) · `mw_reward_ledger` (교환 포인트 원장 +사용/−환불) · `mw_academy_giftishow_settings` (학원별 기프티쇼 키 · 정책 없음 = RPC 로만) |
| RPC(학생) | `mw_reward_shop()` `mw_redeem_reward(p_item, p_phone)` |
| RPC(선생님) | `mw_reward_admin()` `mw_reward_item_save(p_id, p_data)` `mw_reward_item_delete(p_id)` `mw_reward_seed_templates()` `mw_update_reward_order(p_order, p_status, p_tr, p_error)` |
| RPC(원장) | `mw_giftishow_get()` `mw_giftishow_save(p_data)` — 키는 끝 4자리 힌트만 내려보내고 원문은 서버에만 보관 |
| RLS | `mw_reward_items`·`mw_reward_orders` 는 내 학원/자기 주문만 select(쓰기 정책 없음). `mw_reward_ledger`·`mw_academy_giftishow_settings` 는 정책 없음 (RPC 로만) |
| Edge Function | `supabase/functions/giftishow-send/index.ts` — 기프티쇼 비즈 `https://bizapi.giftishow.com/bizApi/send` (`application/x-www-form-urlencoded`) 호출 |

## 교환 포인트 규칙

- **교환 포인트 = (mw_ledger 합계 − mw_xp_spend 합계) − mw_reward_ledger 합계** (0 아래로 내려가지 않음) = 받은 XP 중 아직 상점에서 쓰지 않은 몫.
- 학생이 교환해도 `mw_monsters.xp`·`mw_ledger`·`mw_points`(⭐ 칭찬 포인트)는 그대로 → **몬스터 레벨·진화, 주간 칭찬모아 정산에 영향 없음**.
- 원장이 [취소·환불] 하면 환불 행(−)이 남아 포인트가 돌아오고 수량(stock)도 복구됩니다. 지급 완료된 주문은 취소할 수 없습니다.

## 적용 순서

1. Supabase → SQL Editor → `migration_gifticon_shop.sql` 전체 붙여넣고 Run
2. Edge Function 배포: `supabase functions deploy giftishow-send --project-ref <ref>`
3. (선택) `supabase secrets set GIFTISHOW_API_CODE=0204 GIFTISHOW_DEV_YN=N GIFTISHOW_GUBUN=I`
4. `index.html` 배포(main 머지 후) — 마이그레이션 전에는 학생·선생님 화면의 보상 상점이 자동으로 숨겨집니다.

## 확인

```sql
select table_name from information_schema.tables where table_name like 'mw_reward%' or table_name = 'mw_academy_giftishow_settings';
select code, (select count(*) from mw_reward_items i where i.academy_id = a.id) items from mw_academies a order by created_at;
-- 원장 세션
select * from mw_giftishow_get();       -- 키 원문 없이 힌트만
select * from mw_reward_admin();
```
