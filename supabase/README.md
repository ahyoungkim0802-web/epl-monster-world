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
