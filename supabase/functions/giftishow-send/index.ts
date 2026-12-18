// =====================================================================
// MONSTER WORLD · 기프티쇼 비즈(kt alpha) 기프티콘 발송 Edge Function — 템플릿
// ---------------------------------------------------------------------
// 학원 원장님이 몬스터월드 「보상 상점 → 기프티쇼 비즈 API 연결」에 넣은 자기 학원 키로
// 대기 중인 기프티콘 주문을 실제 발송합니다. 키는 Edge Function(서버) 안에서만 읽고 응답·로그에 남기지 않습니다.
//
// 배포
//   supabase functions deploy giftishow-send --project-ref <프로젝트ref>
//   (SUPABASE_URL · SUPABASE_SERVICE_ROLE_KEY 는 Supabase 가 자동 주입)
//   선택 시크릿(없으면 기본값):
//     supabase secrets set GIFTISHOW_API_URL=https://bizapi.giftishow.com/bizApi/send
//     supabase secrets set GIFTISHOW_API_CODE=0204      # 발급받은 API 코드(발송 api_code) — 기프티쇼 가이드에서 확인
//     supabase secrets set GIFTISHOW_DEV_YN=N           # N = 운영, Y = 테스트 계정
//     supabase secrets set GIFTISHOW_GUBUN=I             # 발송 구분(가이드 값으로 조정: I 또는 N 등)
//     supabase secrets set GIFTISHOW_SUCCESS_CODES=0000 # 성공 응답 코드(쉼표로 구분) — 기프티쇼 응답 규격에서 확인
//
// 호출 (index.html 이 supabase.functions.invoke('giftishow-send', {body}) 로 부릅니다)
//   Authorization: Bearer <로그인 세션 JWT>  (필수)
//   { "order_id": "<mw_reward_orders.id>" }
//       → 대기(pending)·실패(failed) 상태의 기프티콘 주문을 발송하고 주문 상태를 fulfilled/failed 로 바꿉니다.
//   { "test": true, "phone": "01012345678", "goods_code": "00DF00017" }
//       → 원장 계정의 연동 확인용 테스트 발송(실제 발송 · 기프티쇼 예치금 차감 · 주문/포인트와 무관)
//
// 흐름
//   1) 요청자 JWT 확인 → mw_profiles 에서 선생님·활성·같은 학원 확인 (테스트는 원장 is_admin 만)
//   2) 주문 조회(같은 학원 · giftishow · pending/failed) + 학원 기프티쇼 설정 조회
//   3) 기프티쇼 비즈 API 호출 — POST, Content-Type: application/x-www-form-urlencoded, Accept: application/json
//   4) 성공: status='fulfilled', fulfilled_at, giftishow_tr_id / 실패: status='failed', error_message
//
// ⚠ 기프티쇼 비즈 API 는 발급된 계정·API 코드마다 요청/응답 필드가 조금 다를 수 있습니다.
//    발송 전에 기프티쇼 비즈 개발 가이드에서 ① api_code ② gubun ③ 성공 응답 코드 ④ 응답의 거래번호 필드 위치를
//    한 번 확인하고 아래 상수/파서를 맞춰 주세요.
// =====================================================================

import { createClient, type SupabaseClient } from 'npm:@supabase/supabase-js@2.45.4';

const GIFTISHOW_URL = Deno.env.get('GIFTISHOW_API_URL') ?? 'https://bizapi.giftishow.com/bizApi/send';
const GIFTISHOW_API_CODE = Deno.env.get('GIFTISHOW_API_CODE') ?? '0204';
const GIFTISHOW_DEV_YN = Deno.env.get('GIFTISHOW_DEV_YN') ?? 'N';
const GIFTISHOW_GUBUN = Deno.env.get('GIFTISHOW_GUBUN') ?? 'I';
const SUCCESS_CODES = new Set(
  (Deno.env.get('GIFTISHOW_SUCCESS_CODES') ?? '0000,0001,00,0,200').split(',').map((s) => s.trim()).filter(Boolean),
);
const ALLOW_ORIGIN = Deno.env.get('GIFTISHOW_ALLOW_ORIGIN') ?? '*';

const CORS = {
  'Access-Control-Allow-Origin': ALLOW_ORIGIN,
  'Access-Control-Allow-Headers': 'authorization, x-client-info, apikey, content-type',
  'Access-Control-Allow-Methods': 'POST, OPTIONS',
};

function json(body: Record<string, unknown>, status = 200): Response {
  return new Response(JSON.stringify(body), {
    status,
    headers: { ...CORS, 'Content-Type': 'application/json; charset=utf-8' },
  });
}

type Settings = {
  academy_id: string;
  auth_key: string;
  auth_token: string;
  user_id: string;
  callback_no: string;
  is_enabled: boolean;
};

type SendOptions = { phone: string; goodsCode: string; trId: string; title: string; msg: string };
type SendResult = { ok: boolean; code: string; message: string; tr_id: string | null; error: string | null };

/** 전화번호에서 숫자만 남깁니다. (01012345678 형태) */
function digits(s: unknown): string {
  return String(s ?? '').replace(/[^0-9]/g, '');
}

/** 기프티쇼 설정에서 비어 있는 필수 항목 이름들 */
function missingFields(s: Settings | null): string[] {
  const miss: string[] = [];
  if (!s || !String(s.auth_key ?? '').trim()) miss.push('인증키');
  if (!s || !String(s.auth_token ?? '').trim()) miss.push('토큰');
  if (!s || !String(s.user_id ?? '').trim()) miss.push('회원 ID');
  if (!s || !String(s.callback_no ?? '').trim()) miss.push('발신번호');
  return miss;
}

/** 기프티쇼 비즈 발송 API (application/x-www-form-urlencoded) */
async function sendGiftishow(s: Settings, o: SendOptions): Promise<SendResult> {
  const form = new URLSearchParams();
  form.set('api_code', GIFTISHOW_API_CODE);
  form.set('custom_auth_code', s.auth_key.trim());
  form.set('custom_auth_token', s.auth_token.trim());
  form.set('dev_yn', GIFTISHOW_DEV_YN);
  form.set('goods_code', o.goodsCode);
  form.set('mms_title', o.title.slice(0, 40));
  form.set('mms_msg', o.msg.slice(0, 800));
  form.set('callback_no', digits(s.callback_no));   // 가라 번호(예: 12341234)는 발송되지 않으니 실제 발신번호
  form.set('phone_no', o.phone);
  form.set('tr_id', o.trId);
  form.set('user_id', s.user_id.trim());
  form.set('gubun', GIFTISHOW_GUBUN);

  try {
    const res = await fetch(GIFTISHOW_URL, {
      method: 'POST',
      headers: { 'Content-Type': 'application/x-www-form-urlencoded', Accept: 'application/json' },
      body: form.toString(),
      signal: AbortSignal.timeout(15000),
    });
    const rawText = await res.text();
    let body: any = null;
    try { body = JSON.parse(rawText); } catch { /* JSON 이 아니면 아래에서 텍스트로 처리 */ }

    const result = body?.result ?? body ?? {};
    const single = Array.isArray(result) ? (result[0] ?? {}) : result;
    const code = String(body?.code ?? body?.resultCode ?? single?.code ?? '').trim();
    const message = String(body?.message ?? body?.msg ?? single?.message ?? single?.msg ?? rawText.slice(0, 200)).trim();
    const trId = String(single?.tr_id ?? single?.trId ?? single?.tr_no ?? body?.tr_id ?? o.trId ?? '').trim() || null;

    const ok = res.ok && (SUCCESS_CODES.has(code) || body?.success === true);
    return {
      ok,
      code,
      message,
      tr_id: ok ? (trId ?? o.trId) : null,
      error: ok ? null : `기프티쇼 응답: ${message || ('HTTP ' + res.status)}${code ? ' (code ' + code + ')' : ''}`,
    };
  } catch (e) {
    return { ok: false, code: '', message: '', tr_id: null, error: '기프티쇼 API 연결 실패: ' + String((e as Error)?.message ?? e).slice(0, 200) };
  }
}

/** 주문 상태를 failed 로 남깁니다(발송 실패 기록 — 포인트 환불은 원장이 [취소 및 포인트 환불]로) */
async function markOrder(admin: SupabaseClient, orderId: string, error: string) {
  await admin
    .from('mw_reward_orders')
    .update({ status: 'failed', updated_at: new Date().toISOString(), error_message: error.slice(0, 300) })
    .eq('id', orderId)
    .in('status', ['pending', 'failed']);
}

Deno.serve(async (req: Request) => {
  if (req.method === 'OPTIONS') return new Response('ok', { headers: CORS });
  if (req.method !== 'POST') return json({ ok: false, error: 'POST 요청만 받습니다.' }, 405);

  const SUPABASE_URL = Deno.env.get('SUPABASE_URL')!;
  const SERVICE_KEY = Deno.env.get('SUPABASE_SERVICE_ROLE_KEY')!;
  if (!SUPABASE_URL || !SERVICE_KEY) return json({ ok: false, error: '함수 환경 변수가 준비되지 않았습니다.' }, 500);

  const token = (req.headers.get('Authorization') ?? '').replace(/^Bearer\s+/i, '').trim();
  if (!token) return json({ ok: false, error: '로그인이 필요합니다.' }, 401);

  const admin = createClient(SUPABASE_URL, SERVICE_KEY, { auth: { persistSession: false, autoRefreshToken: false } });

  // 1) 요청자 확인 — 선생님 계정만
  const { data: userData, error: userErr } = await admin.auth.getUser(token);
  const user = userData?.user;
  if (userErr || !user) return json({ ok: false, error: '로그인 세션을 확인하지 못했습니다.' }, 401);

  const { data: profile } = await admin
    .from('mw_profiles')
    .select('id, role, active, academy_id, is_admin')
    .eq('id', user.id)
    .maybeSingle();
  if (!profile || profile.role !== 'teacher' || !profile.active) {
    return json({ ok: false, error: '선생님 계정만 기프티콘을 발송할 수 있습니다.' }, 403);
  }

  let payload: { order_id?: string; test?: boolean; phone?: string; goods_code?: string };
  try {
    payload = await req.json();
  } catch {
    return json({ ok: false, error: '요청 본문이 올바르지 않습니다.' }, 400);
  }

  // 2) 이 학원의 기프티쇼 설정 (키는 함수 밖으로 내보내지 않습니다)
  const { data: settingsRow } = await admin
    .from('mw_academy_giftishow_settings')
    .select('academy_id, auth_key, auth_token, user_id, callback_no, is_enabled')
    .eq('academy_id', profile.academy_id)
    .maybeSingle();
  const settings = (settingsRow ?? null) as Settings | null;

  // ⓐ 테스트 발송 (원장 전용 · 주문/포인트와 무관 · 실제 발송됨)
  if (payload.test) {
    if (!profile.is_admin) return json({ ok: false, error: '테스트 발송은 원장 계정에서만 할 수 있습니다.' }, 403);
    const phone = digits(payload.phone);
    const goodsCode = String(payload.goods_code ?? '').trim();
    if (!/^[0-9]{10,11}$/.test(phone)) return json({ ok: false, error: '휴대폰 번호를 확인해 주세요. (예: 01012345678)' }, 400);
    if (!/^[A-Za-z0-9_-]{3,40}$/.test(goodsCode)) return json({ ok: false, error: '기프티쇼 상품코드를 확인해 주세요.' }, 400);
    const miss = missingFields(settings);
    if (miss.length) return json({ ok: false, error: '기프티쇼 설정이 필요합니다: ' + miss.join(', ') }, 400);

    const r = await sendGiftishow(settings!, {
      phone,
      goodsCode,
      trId: 'TEST-' + crypto.randomUUID().slice(0, 18),
      title: 'MONSTER WORLD 테스트 발송',
      msg: '기프티쇼 비즈 연동 테스트 발송입니다.',
    });
    console.log('giftishow test', { academy: profile.academy_id, ok: r.ok, code: r.code });
    return json({ ok: r.ok, test: true, code: r.code, message: r.message, giftishow_tr_id: r.tr_id, error: r.error });
  }

  // ⓑ 주문 발송
  const orderId = String(payload.order_id ?? '').trim();
  if (!/^[0-9a-f-]{36}$/i.test(orderId)) return json({ ok: false, error: '주문 번호가 올바르지 않습니다.' }, 400);

  const { data: order } = await admin.from('mw_reward_orders').select('*').eq('id', orderId).maybeSingle();
  if (!order || order.academy_id !== profile.academy_id) return json({ ok: false, error: '주문을 찾을 수 없습니다.' }, 404);
  if (order.reward_type !== 'giftishow') return json({ ok: false, error: '기프티콘 상품 주문이 아닙니다.' }, 400);
  if (!['pending', 'failed'].includes(order.status)) {
    return json({ ok: false, error: '대기 중인 주문만 발송할 수 있습니다. (지금 상태: ' + order.status + ')' }, 409);
  }
  if (!settings || !settings.is_enabled) {
    return json({ ok: false, error: '기프티쇼 연동이 꺼져 있습니다. 원장님께 [보상 상점 → 기프티쇼 비즈 API 연결] 설정을 요청하세요.' }, 400);
  }
  const miss = missingFields(settings);
  if (miss.length) return json({ ok: false, error: '기프티쇼 설정이 필요합니다: ' + miss.join(', ') }, 400);

  const phone = digits(order.recipient_phone);
  if (!/^[0-9]{10,11}$/.test(phone)) {
    await markOrder(admin, order.id, '수신 휴대폰 번호가 없습니다.');
    return json({ ok: false, error: '수신 휴대폰 번호가 없습니다.' }, 400);
  }

  let goodsCode = '';
  if (order.item_id) {
    const { data: item } = await admin
      .from('mw_reward_items')
      .select('giftishow_goods_code')
      .eq('id', order.item_id)
      .maybeSingle();
    goodsCode = String(item?.giftishow_goods_code ?? '').trim();
  }
  if (!goodsCode) {
    await markOrder(admin, order.id, '상품에 기프티쇼 상품코드가 없습니다.');
    return json({ ok: false, error: '상품에 기프티쇼 상품코드가 없습니다.' }, 400);
  }

  // 주문 1건 = 거래 1건. 주문 id 를 tr_id 로 보내 중복 발송을 막습니다.
  const r = await sendGiftishow(settings, {
    phone,
    goodsCode,
    trId: order.id,
    title: 'MONSTER WORLD 보상',
    msg: `${order.item_title} — 몬스터월드 보상으로 보내드립니다.`,
  });

  if (r.ok) {
    const tr = r.tr_id || order.id;
    await admin
      .from('mw_reward_orders')
      .update({
        status: 'fulfilled',
        fulfilled_at: new Date().toISOString(),
        updated_at: new Date().toISOString(),
        giftishow_tr_id: tr,
        error_message: null,
      })
      .eq('id', order.id)
      .in('status', ['pending', 'failed']);
    console.log('giftishow send ok', { order: order.id, academy: profile.academy_id, tr });
    return json({ ok: true, order_id: order.id, status: 'fulfilled', giftishow_tr_id: tr, code: r.code, message: r.message });
  }

  const errMsg = (r.error ?? '기프티쇼 발송에 실패했습니다.').slice(0, 300);
  await markOrder(admin, order.id, errMsg);
  console.log('giftishow send failed', { order: order.id, academy: profile.academy_id, code: r.code });
  return json({ ok: false, order_id: order.id, status: 'failed', code: r.code, message: r.message, error: errMsg });
});
