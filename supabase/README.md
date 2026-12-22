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

---

# supabase/migration_onboarding_admin.sql — 학원 세팅 자동화(온보딩 어드민) · Phase 1

**셀프 온보딩을 대신하는 '운영사가 세팅해 주는' 모델**입니다. EPL 학원의 단어장·보상 상점·기준 설정을
**표준 세팅 템플릿** 하나로 복사해 두고, 구매자 신청이 들어오면 **승인 한 번**으로 새 학원에 그대로 복사합니다.
`schema.sql` → `migration_saas_v1.sql` → `migration_gifticon_shop.sql` → (`os_allinone.sql`) → 이 파일 순서로 SQL Editor 에서 실행하세요.

| 구분 | 내용 |
|---|---|
| 템플릿 | `mw_setup_templates`(키 `epl_standard` · 설정 JSON) · `mw_setup_template_words`(단어) · `mw_setup_template_rewards`(보상 상품). `mw_ops_template_snapshot('epl')` 이 EPL 학원의 현재 데이터를 **읽어서** 복사(원본 불변). 원본에 보상이 없으면 추천 0원 3종으로 채움 |
| 신청 | `mw_onboarding_applications` — 학원명·원장명·연락처·학생 수·희망 코드·참고 · 상태(pending/approved/rejected/failed) · academy_code · error_step · error_message · result |
| 초대 | `mw_academy_secrets.join_code`(학생 초대 코드 · 선생님 코드와 별개) |
| 함수(anon) | `mw_apply_inquiry(학원명, 원장명, 연락처, 학생수, 희망코드, 메모)` · `mw_join_info(학원코드, 초대코드)` |
| 함수(본사 원장) | `mw_ops_onboarding_list` · `mw_ops_onboarding_approve(id, code)` · `mw_ops_onboarding_reject(id)` · `mw_ops_template_get` · `mw_ops_template_snapshot(from_code, name)` · `mw_ops_template_reward_save(id, data)` · `mw_ops_template_reward_delete(id)` · `mw_ops_template_reward_seed()` |
| 함수(선생님/원장) | `mw_join_student(초대코드, 이름)` · `mw_join_link_get()` · `mw_join_code_reset()`(원장) |

## 승인 한 번이 하는 일 (`mw_ops_onboarding_approve` — 한 트랜잭션)

1. `code` 학원 코드 확인(비우면 `mw`+5자 자동 생성 · 희망 코드가 있으면 그것)
2. `template` 표준 템플릿 확인(없거나 비어 있으면 실패)
3. `academy` 새 학원 생성 — plan `standard`(학생 200명 · 월 19,000원) · billing_status `active` · preset `epl`
4. `secrets` 선생님 코드(8자) · 학생 초대 코드(8자) 발급
5. `words` 템플릿 단어 → `mw_words` 복사
6. `rewards` 템플릿 보상 → `mw_reward_items` 복사
7. `settings` 템플릿 설정 → `mw_settings` 복사
8. `finish` 신청 행 `approved` · `result`(개수) 기록 · 감사로그

중간에 실패하면 그 안의 변경(학원·시크릿·단어·보상·설정)은 **전부 롤백**되고, 신청 행에
`status='failed'` · `error_step`(위 영어 키) · `error_message` 만 남깁니다. 화면은 멈춘 단계를 보여 주고 **[다시 시도]**를 제공합니다.

## 템플릿 → 학원 복사 원칙
- 복사 후 서로 독립: 템플릿을 고치거나 다시 만들어도 이미 세팅한 학원의 단어·보상·설정은 바뀌지 않습니다.
- EPL 학원(코드 `epl`, `is_owner=true`)은 읽기만 합니다.
- 이 파일에는 단어 데이터가 없습니다(실행 시점에 DB 안에서만 복사).

## 화면
- 본사 원장(EPL 원장 계정) 로그인 → 선생님 화면 **「학원 세팅」** 탭: 승인 대기 / 실패(멈춘 단계) / 세팅 완료(학원 코드·선생님 링크·학생 초대 링크 복사) / 표준 세팅 템플릿(다시 만들기·보상 편집).
- 로그인 화면 **「학원 세팅 신청하기」**(anon `mw_apply_inquiry`) → 신청 접수 → 어드민 '승인 대기'에 쌓임.
- **선생님 링크** `/?a=학원코드&c=선생님코드` → 「선생님 계정 만들기」 폼에 코드가 미리 채워짐 → 첫 계정이 원장(is_admin).
- **학생 초대 링크** `/?a=학원코드&j=초대코드` → 이름·아이디·비밀번호만 정하면 바로 입학(`mw_join_student`, 담당 선생님=원장, 단어장 시작 위치 자동 1권 1Unit). 학생 탭에서 링크 복사·재발급(원장).
- 마이그레이션 전 화면: 신청 폼은 "준비 중" 안내, 「학원 세팅」 탭을 열면 서버 반영 전 안내가 보입니다.

## 확인 쿼리

```sql
select key, name, version, updated_at from mw_setup_templates;
select count(*) from mw_setup_template_words;   select title, cost_points, reward_type from mw_setup_template_rewards;
select academy_name, status, academy_code, error_step, error_message from mw_onboarding_applications order by created_at desc;
-- 본사 원장 세션
select mw_ops_onboarding_list();
select join_code is not null as has_join_code from mw_academy_secrets s join mw_academies a on a.id=s.academy_id where a.code='epl';
```

> `schema.sql` 을 다시 실행하면 맨 끝 권한 부여가 anon 권한을 회수하므로, 그 뒤에는 이 파일도 다시 실행하세요(`mw_apply_inquiry` · `mw_join_info` anon 권한).

---

# supabase/migration_aicon_shop.sql — 에이콘(aicon) 보상 상점 · '칭찬모아 모델'

`schema.sql` → `migration_saas_v1.sql` → `migration_gifticon_shop.sql` → `migration_onboarding_admin.sql` → **이 파일** 순서로 SQL Editor 에서 한 번에 실행하세요(여러 번 실행해도 안전).
`schema.sql` 을 다시 실행했다면 **saas_v1 → gifticon_shop → onboarding_admin → aicon_shop 순서로 모두 다시** 실행하세요.

**구조 = 본사 마스터 키 1개 + 학원별 예치금 차감** (칭찬모아와 같은 모델)
- 본사(EPL 학원 · `is_owner`)가 에이콘 API 키 1개를 Edge Function 시크릿 `AICON_API_KEY` 에 두고, 학원별 예치금을 충전·관리합니다.
- 각 학원은 자기 예치금 한도 안에서 학생에게 에이콘 쿠폰(기프티콘)을 발송합니다. 학원은 에이콘에 따로 가입하지 않습니다.

| 구분 | 내용 |
|---|---|
| 테이블 | `mw_aicon_settings` (발송 사용·방식·발신자명 — **키는 저장하지 않음**) · `mw_academy_credits` (학원별 예치금 잔액·누계) · `mw_credit_ledger` (예치금 원장 `charge`/`deduct`/`refund`/`adjust`) |
| 컬럼 | `mw_reward_items`·`mw_reward_orders` 에 `aicon_coupon_id` `aicon_coupon_name` `aicon_price`(액면가) `aicon_purchase_price`(실구매가=차감액) · 주문에 `aicon_issuance_id` `aicon_order_number` `aicon_coupon_status` `aicon_message_status` `aicon_view_url` `deposit_charged` `deposit_status` (`none/charged/refunded/test`) · `reward_type='aicon'` · 주문 `status='processing'` |
| RPC(학생) | `mw_reward_shop()` · `mw_redeem_reward(상품, 번호)` — 에이콘 상품은 **학원 예치금 ≥ 실구매가** 일 때만 교환 |
| RPC(선생님) | `mw_reward_admin()` (내 학원 예치금 `credit` 포함) · `mw_reward_item_save` (에이콘 쿠폰 필드) · `mw_update_reward_order` (취소 시 차감된 예치금 자동 환불) |
| RPC(본사) | `mw_credit_owner_list()` · `mw_credit_owner_adjust(학원, 금액±, 메모)` · `mw_aicon_settings_get()` · `mw_aicon_settings_save(p_data)` |
| RPC(서버 전용) | `mw_aicon_credit_take` · `mw_aicon_credit_refund` — `service_role`(Edge Function)만 실행 · 주문 행 잠금 + 잔액 확인을 한 트랜잭션으로 |
| Edge Function | `supabase/functions/aicon-send/index.ts` — `AICON_API_KEY` 로 에이콘 API 호출(카탈로그·발송·발급 조회·재발송·잔액) |
| 화면 | 선생님 「보상 상점」: 에이콘 예치금 잔액·연결 상태 · 상품에 「에이콘 기프티콘」 종류 + 쿠폰 찾기 · 주문 **[에이콘 발송] → [발송 결과 확인]**. 본사 원장 「예치금 관리」 탭: 학원별 충전·조정 · 예치금 원장 · 에이콘 계정 잔액·발송 설정·테스트 발송 |

## 예치금 차감 규칙
- `AICON_API_KEY` 가 `live_sk_...` 일 때만 차감합니다. 테스트 키(`test_sk_...`)는 실제 발송·크레딧 차감이 없으므로 예치금 원장도 움직이지 않습니다(`deposit_status='test'`).
- 발송 요청 전 `mw_aicon_credit_take` 가 잔액을 확인하고 차감한 뒤 에이콘에 알림톡(또는 문자)을 보냅니다. 잔액 부족이면 `402 INSUFFICIENT_DEPOSIT` · 주문 `failed`.
- 에이콘 응답이 실패(4xx/5xx)했거나 나중에 발송 실패(`message.status=FAILED` · `coupon.status=CANCELED/FAIL`)로 확인되면 `mw_aicon_credit_refund` 가 차감액을 되돌립니다. 주문별 차감·환불 합계로 중복을 막으므로 실패 후 다시 발송하면 새로 차감합니다.
- 발송은 비동기(202 Accepted)입니다. 결과는 `{action:'status'}` → `GET /v1/coupons/issued?orderId=<주문id>` 로 확인하며, `SENT` 면 `fulfilled` 로 반영합니다(반영까지 최대 3분).

## 적용 순서 (1회)
1. Supabase → SQL Editor → `migration_aicon_shop.sql` 전체 붙여넣고 Run
2. Edge Function 배포 · 시크릿 등록
   ```bash
   supabase functions deploy aicon-send --project-ref <ref>
   supabase secrets set AICON_API_KEY=test_sk_...     # 검증 후 live_sk_... 로 교체
   ```
3. `index.html` 배포 (선생님 「보상 상점」·본사 「예치금 관리」 탭)
4. 본사 원장 로그인 → 「예치금 관리」에서 각 학원 예치금 충전 → 「보상 상점」에서 에이콘 상품 등록

## 확인 쿼리

```sql
select table_name from information_schema.tables where table_name in ('mw_aicon_settings','mw_academy_credits','mw_credit_ledger');
select conname, pg_get_constraintdef(oid) from pg_constraint where conname in ('mw_reward_items_reward_type_check','mw_reward_orders_status_check','mw_reward_orders_deposit_status_check');
-- 본사 원장 세션
select mw_credit_owner_list();
select mw_credit_owner_adjust((select id from mw_academies where is_owner limit 1), 50000, '운영 테스트 충전');
```
