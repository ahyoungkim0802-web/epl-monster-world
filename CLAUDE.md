# MONSTER WORLD — 프로젝트 안내 (CLAUDE.md)

학원용 게임형 영어 학습 웹앱 **MONSTER WORLD**. 여러 학원에 판매하는 제품으로 설계한다.

## 구조
- 단일 `index.html` + Supabase(`schema.sql`). **빌드 과정 없음.**
- 배포: GitHub Pages (main 브랜치 루트 `/`) — https://classpoint.co.kr/ (사용자 도메인. github.io 주소는 여기로 자동 이동)

## 실행 모드
- `index.html` 상단 `CONFIG`가 비어 있으면 **체험 모드**(브라우저 안의 `Demo` 객체로 동작).
- `CONFIG`에 Supabase URL·anon key를 넣으면 **운영 모드**.

## 반드시 지킬 원칙
- 클라이언트는 테이블에 직접 쓰지 않고 **`mw_`로 시작하는 RPC 함수만 호출**한다.
  권한 검증·중복 지급 방지·학원 간 분리는 모두 `schema.sql`의 서버 함수와 RLS가 담당한다.
  이 원칙을 깨는 수정은 하지 말 것.
- 체험 모드(`Demo` 객체)와 서버 함수는 **같은 규칙을 구현**한다. 규칙을 바꾸면 양쪽을 함께 고칠 것.
- `schema.sql`은 **여러 번 실행해도 안전하게** 유지할 것.
- **단어장(학원 교재 단어) 데이터는 저장소에 절대 넣지 않는다.** 단어는 선생님이 화면에서 올려 학원별로 DB(`mw_words`)에만 저장. 체험 모드는 직접 만든 예시 12개(`DEMO_WORDS`)만.
- 단어 배틀의 출제·채점·보상은 서버 함수(`mw_battle_*`)에서만. 정답을 클라이언트로 미리 보내지 않는다.
- ⭐ 칭찬 포인트(`mw_points`)는 주간 정산과 같은 기준으로 쌓이고, 상점에서 쓴 만큼 칭찬모아로 넘어가지 않는다. 잔액·차감·보냄 기록은 서버 함수만 쓴다. XP·진화 레벨은 구매와 무관.
- **실제 선생님 코드·service_role 키는 절대 커밋 금지.** (`schema.sql`의 `'EPL-CHANGE-ME'`는 자리표시자로 그대로 둔다.)

## 그 밖
- **SaaS v1(학원 자체 개설·무료 체험·요금제 잠금)**: `supabase/migration_saas_v1.sql`. `schema.sql`을 다시 실행하면 이 파일이 바꾼 함수(`mw_claim_teacher`·`mw_activate_student`·`mw_power`)가 되돌아가므로, **schema.sql 실행 뒤에는 migration을 다시 실행**한다. 화면은 migration 전이면 체험 배너를 숨기고 학원 개설을 막는다(계정만 만들어지는 사고 방지).
- **카드·간편결제(리틀리)**: `index.html` `BILLING.plans`의 `card` URL로 연결한다. 단일 요금제 `standard` = 오픈 특가 월 19,000원(부가세 포함 · `vatIncluded: true`) · 학생 200명까지 · 전 기능 — 리틀리 `litt.ly/eplenglish/sale/WdJa7ld`. 결제 후 학원 코드는 구매 시 요청사항으로 받는다. 계좌이체·세금계산서 신청(`mw_billing_request`)은 그대로 유지.
- 몬스터 그림은 임시 SVG. `mw_species.forms`의 `image_url`로 교체 가능.
- 방 꾸미기 아이템 54종의 기본 그림은 `assets/items/`(임시 시안). 아이템 관리 화면에서 PNG를 올리면 `mw_shop_items.image_url`로 바뀐다. `SHOP_SEED`·`ITEM_META`(index.html)와 schema.sql의 아이템 기본 정보는 같아야 한다.
- 화면 문구는 한국어, 과장 없는 차분한 톤.

- 방 테마 그림: assets/themes/<id>.webp(1448×1086, 4:3)·카드용 assets/themes/thumb/<id>.webp(480). index.html THEME_ART 에 ID를 적으면 기본 그림으로 쓰임. 원장이 아이템 관리에서 올린 image_url 이 있으면 그것이 우선. t_star·t_space 는 그림 없음(칸 배치 방). 그림 방은 몬스터가 앞쪽 러그 영역(RM_ART)만 걸어 다니고, 그림 위 파티클 효과는 끔.
- v2.28 방 테마 30종 추가(THEME_NEW, schema v2.28). THEME_NEW_ID 테마는 그림(THEME_ART 또는 image_url)이 있을 때만 학생 상점에 보임. 프롬프트: ~/Downloads/MONSTER WORLD 새 방 테마 30종 프롬프트.txt
- **보상 상점(자체 보상·기프티쇼)**: `supabase/migration_gifticon_shop.sql` + Edge Function `supabase/functions/giftishow-send/index.ts`. 교환 포인트(`mw_reward_balance`) = 받은 XP − `mw_xp_spend` − `mw_reward_ledger` (0 미만 없음). 교환해도 몬스터 XP·레벨·진화와 ⭐ 칭찬 포인트(`mw_points`)는 그대로다. 기프티쇼 키(`mw_academy_giftishow_settings`)는 정책 없음 = RPC(`mw_giftishow_get/save`, 원장 전용)로만, 화면에는 끝 4자리만. 화면의 `W.rewards`/`UI.rwAdmin` 은 마이그레이션 전이면 null 로 남아 보상 상점이 숨는다. 변경 시 `Demo.F.reward_*` 와 서버 함수 규칙을 함께 고친다.
- **에이콘 보상 상점('칭찬모아 모델')**: `supabase/migration_aicon_shop.sql` + Edge Function `supabase/functions/aicon-send/index.ts`. 본사 마스터 키 1개(`AICON_API_KEY` 시크릿 · DB에 저장 안 함) + 학원별 예치금(`mw_academy_credits`·`mw_credit_ledger`). `reward_type='aicon'` 상품은 `aicon_coupon_id`·`aicon_price`·`aicon_purchase_price`·`aicon_image_url`(학생 상점 사진 · https만)을 쓰고, 라이브 키 발송 때만 `mw_aicon_credit_take`로 원자적 차감(실패 시 `mw_aicon_credit_refund` 환불). 본사 학원(`is_owner`)은 예치금 확인·차감 없이 에이콘 크레딧만 쓴다(`mw_credit_exempt` · 체험 모드 `Demo.rwExempt`). 주문 `status`에 `processing` 추가. 본사 원장은 「예치금 관리」 탭(`mw_credit_owner_*` · `mw_aicon_settings_*`). 실행 순서: schema → saas_v1 → gifticon_shop → onboarding_admin → **aicon_shop** (schema 재실행 뒤에는 전부 다시). 화면의 `W.rewards`/`UI.rwAdmin`/`UI.rwAicon`/`UI.creditAdmin` 은 마이그레이션 전이면 null 로 남는다. 변경 시 `Demo.F.reward_*`·`Demo.aiconSend` 와 서버 함수 규칙을 함께 고친다.
- **학원 세팅 자동화(온보딩 어드민)**: `supabase/migration_onboarding_admin.sql`(schema → saas_v1 → gifticon_shop 뒤에 실행). 표준 세팅 템플릿(`mw_setup_templates`·`_words`·`_rewards`, 키 `epl_standard`)을 EPL 학원 데이터로 한 번 만들고(`mw_ops_template_snapshot`), 구매자 신청(`mw_onboarding_applications` · anon `mw_apply_inquiry`)을 승인하면(`mw_ops_onboarding_approve`) 학원·단어장·보상 상점·기준 설정을 한 트랜잭션으로 복사하고 선생님 코드·학생 초대 코드(`mw_academy_secrets.join_code`)를 발급한다. 중간에 실패하면 롤백하고 신청 행에 `status='failed'`·`error_step`·`error_message`(화면은 멈춘 단계 표시 · 다시 시도). 화면: 본사 원장 전용 「학원 세팅」 탭(승인·템플릿 편집), 로그인 화면 「학원 세팅 신청하기」(구 셀프 개설 CTA 대체 · `mw_open_academy` 함수는 그대로 둠), 선생님 링크 `/?a=코드&c=선생님코드`, 학생 초대 링크 `/?a=코드&j=초대코드` → `mw_join_student`(입학 시 `mw_word_pos` 1권 1Unit 자동). `schema.sql` 재실행 뒤에는 이 파일도 다시 실행(anon 권한).
