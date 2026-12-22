# aicon-send — 에이콘(aicon) 쿠폰 발송 Edge Function ('칭찬모아 모델')

본사 마스터 키 1개(`AICON_API_KEY`)로 여러 학원의 기프티콘 주문을 대신 발송하고,
**학원별 예치금(`mw_academy_credits`)** 에서 실구매가만큼 원자적으로 차감합니다.
본사 학원(`mw_academies.is_owner`)은 예치금을 확인·차감하지 않고 에이콘 크레딧만 씁니다(`mw_credit_exempt`).
키는 이 함수(서버 시크릿) 안에서만 읽고 응답·로그·DB에 남기지 않습니다.

## 준비 (1회)

```bash
# 1) SQL — Supabase SQL Editor 에서 supabase/migration_aicon_shop.sql 실행
# 2) 함수 배포
supabase functions deploy aicon-send --project-ref <프로젝트ref>
# 3) 마스터 키 등록 (테스트 키 test_sk_... 로 먼저 검증 → live_sk_... 로 교체)
supabase secrets set AICON_API_KEY=test_sk_...
```

| 환경 변수 | 기본값 | 설명 |
|---|---|---|
| `AICON_API_KEY` | (없음 · 필수) | 에이콘 API Secret Key. `test_sk_...` = 검증만(실제 발송·차감 없음), `live_sk_...` = 실발송·예치금 차감 |
| `AICON_API_BASE_URL` | `https://api.aiconbiz.kr` | 에이콘 API 주소 |
| `AICON_ALLOW_ORIGIN` | `*` | CORS 허용 origin |

`SUPABASE_URL` · `SUPABASE_SERVICE_ROLE_KEY` 는 Supabase 가 자동으로 넣어 줍니다.
에이콘 콘솔에서 이 키의 **허용 IP** 를 켰다면 Supabase Edge Function 의 아웃바운드 IP 도 등록해야 합니다(끄면 키만으로 호출).

## 호출 (index.html `api.aiconSend` → `supabase.functions.invoke('aicon-send', { body })`)

`Authorization: Bearer <로그인 세션 JWT>` 필요 · 선생님(`teacher`, `active`)만. `account` · `test` 는 본사 원장(`mw_is_owner`)만.

```jsonc
{ "action": "info" }                                   // 키 설정 여부 · 키 모드(test/live) · 발송 설정
{ "action": "catalog", "search": "스타벅스", "limit": 20, "cursor": "..." }   // 에이콘 쿠폰 목록
{ "action": "send",    "order_id": "<mw_reward_orders.id>" }                 // 대기·실패 주문 발송
{ "action": "status",  "order_id": "<mw_reward_orders.id>" }                 // 발급 조회 · 결과 반영(실패 시 예치금 환불)
{ "action": "resend",  "order_id": "<mw_reward_orders.id>" }                 // 재발송(최대 3회)
{ "action": "account" }                                                      // (본사) 에이콘 크레딧 잔액 · 사용량
{ "action": "test", "phone": "01012345678", "coupon_id": "cpn_..." }         // (본사) 테스트 발송
```

## 발송 흐름 (`send`)

1. 요청자 확인(선생님 · 학원) → 주문 조회(`reward_type='aicon'`, `pending`/`failed`)
2. **라이브 키일 때만** `mw_aicon_credit_take` 로 학원 예치금을 원자적으로 차감
   (주문 행 잠금 → 잔액 확인 → 차감 + 원장 기록). 잔액 부족이면 `402 INSUFFICIENT_DEPOSIT` · 주문 `failed`
   · 테스트 키는 `deposit_status='test'` 로 표시만 하고 원장을 움직이지 않습니다.
3. 에이콘 `POST /v1/coupons/issued/send/alimtalk` (설정이 `text` 면 `/send/text`)
   · `orderId` 와 `Idempotency-Key` 모두 주문 id → 중복 발송 방지
4. `202 Accepted` → 주문 `processing` · `aicon_issuance_id` 저장
   · 실패 응답 → 예치금 환불(`mw_aicon_credit_refund`) + 주문 `failed` · `error_message`
   · `409 COUPON_SEND_ORDER_ID_CONFLICT` → `GET /v1/coupons/issued?orderId=` 로 기존 결과를 맞춤

## 결과 확인 (`status`)

에이콘 발송은 비동기(반영까지 최대 3분)라서 `GET /v1/coupons/issued?orderId=<order.id>` 로 확인합니다.

| 에이콘 상태 | 주문 상태 | 예치금 |
|---|---|---|
| `message.status = SENT/RESENT` (쿠폰 `ISSUED`) | `fulfilled` · `fulfilled_at` 기록 | 유지 |
| `message.status = FAILED` 또는 `coupon.status = CANCELED/FAIL` | `failed` · 사유 기록 | `charged` 였으면 자동 환불 |
| 그 외(`PENDING/REQUESTED` 등) | `processing` 유지 | 유지 |

## 에이콘 API 메모 (docs.aiconbiz.kr)

- 인증: `Authorization: Basic base64("<secretKey>:")`
- 카탈로그 `GET /v1/coupons?search=&brandId=&categoryId=&limit=&cursor=` → `{ items[], nextCursor }`
- 발급 조회 `GET /v1/coupons/issued?orderId=` → `{ id, coupon:{status,pinNumber,validity,...}, message:{status,deliveredChannel,...}, couponViewUrl }`
- 오류 형식 `{ status, code, message, detail, requestId }`
- 알림톡은 채널·템플릿을 비우면 에이콘 채널(`@ai-con`) · 기본 쿠폰 템플릿으로 나가고, 닿지 않으면 대체 문자(LMS)로 발송됩니다.
- 문자(`text`) 발송은 콘솔에서 사용 신청이 열린 조직만 호출할 수 있습니다(`403 COUPON_SEND_TEXT_NOT_AVAILABLE`).
