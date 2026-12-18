# giftishow-send — 기프티쇼 비즈 기프티콘 발송 Edge Function (템플릿)

몬스터월드 「보상 상점 → 기프티쇼 비즈 API 연결」에 저장한 **학원별 키**로 기프티콘 주문을 발송합니다.
키는 이 함수(서버) 안에서만 읽고 응답·로그·감사 기록에 남기지 않습니다.

## 배포

```bash
supabase functions deploy giftishow-send --project-ref <프로젝트ref>
# 선택 시크릿 (없으면 기본값 사용)
supabase secrets set GIFTISHOW_API_CODE=0204 GIFTISHOW_DEV_YN=N GIFTISHOW_GUBUN=I
```

| 환경 변수 | 기본값 | 설명 |
|---|---|---|
| `GIFTISHOW_API_URL` | `https://bizapi.giftishow.com/bizApi/send` | 발송 API 주소 |
| `GIFTISHOW_API_CODE` | `0204` | 발급받은 API 코드(발송 `api_code`) |
| `GIFTISHOW_DEV_YN` | `N` | `N` 운영 · `Y` 테스트 계정 |
| `GIFTISHOW_GUBUN` | `I` | 발송 구분 — 기프티쇼 가이드 값으로 조정 |
| `GIFTISHOW_SUCCESS_CODES` | `0000,0001,00,0,200` | 성공 응답 코드(쉼표 구분) |
| `GIFTISHOW_ALLOW_ORIGIN` | `*` | CORS 허용 origin |

`SUPABASE_URL` · `SUPABASE_SERVICE_ROLE_KEY` 는 Supabase 가 자동으로 넣어 줍니다.

## 호출 (index.html 의 `api.giftishowSend` 가 `supabase.functions.invoke('giftishow-send', …)` 로 부름)

`Authorization: Bearer <로그인 세션 JWT>` 필요. 선생님(teacher, active)만 호출할 수 있고, 테스트 발송은 원장(`is_admin`)만.

```jsonc
// 1) 주문 발송 — pending/failed 주문을 보내고 fulfilled/failed 로 바꿈
{ "order_id": "<mw_reward_orders.id>" }

// 2) 테스트 발송 — 설정 확인용(실제 발송 · 예치금 차감 · 주문/포인트와 무관)
{ "test": true, "phone": "01012345678", "goods_code": "00DF00017" }
```

응답(항상 JSON):

```jsonc
{ "ok": true, "order_id": "…", "status": "fulfilled", "giftishow_tr_id": "…", "code": "0000", "message": "…" }
{ "ok": false, "order_id": "…", "status": "failed", "code": "…", "message": "…", "error": "기프티쇼 응답: …" }
```

## 요청 파라미터 (application/x-www-form-urlencoded)

`api_code` · `custom_auth_code`(= auth_key) · `custom_auth_token`(= auth_token) · `dev_yn` · `goods_code` · `mms_title` · `mms_msg` · `callback_no` · `phone_no` · `tr_id`(주문 id) · `user_id` · `gubun`

> ⚠ 기프티쇼 비즈 API 는 계정·API 코드마다 요청/응답 필드가 조금 다를 수 있습니다.
> 실제 발송 전에 기프티쇼 비즈 개발 가이드에서 ① `api_code` ② `gubun` ③ 성공 응답 코드 ④ 응답의 거래번호 위치를
> 한 번 확인해 `sendGiftishow` 안의 값/파서를 맞춰 주세요.
