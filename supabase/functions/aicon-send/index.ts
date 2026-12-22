// =====================================================================
// MONSTER WORLD · 에이콘(aicon) 쿠폰 발송 Edge Function — '칭찬모아 모델'
//   본사 마스터 키 1개(AICON_API_KEY) + 학원별 예치금 차감(mw_academy_credits)
// ---------------------------------------------------------------------
// · 키는 이 함수(서버) 안에서만 읽고 응답·로그에 남기지 않습니다.
// · 테스트 키(test_sk_...)로 부르면 실제 발송·크레딧 차감은 없고 검증만 됩니다(예치금 원장도 움직이지 않습니다).
// · 라이브 키(live_sk_...)로 부를 때만 학원 예치금을 원자적으로 차감하고,
//   발송 실패가 확인되면 예치금을 되돌립니다.
//
// 배포
//   supabase functions deploy aicon-send --project-ref <프로젝트ref>
//   supabase secrets set AICON_API_KEY=test_sk_...        # 또는 live_sk_...
//   (SUPABASE_URL · SUPABASE_SERVICE_ROLE_KEY 는 Supabase 가 자동 주입)
//   선택 시크릿:
//     supabase secrets set AICON_API_BASE_URL=https://api.aiconbiz.kr
//     supabase secrets set AICON_ALLOW_ORIGIN=*
//
// 호출 (index.html 의 api.aiconSend 가 supabase.functions.invoke('aicon-send', {body}) 로 부름)
//   Authorization: Bearer <로그인 세션 JWT>  (필수 · 선생님(teacher, active))
//   { "action": "info" }                         → 키 설정 여부 · 키 모드(test/live) · 발송 설정
//   { "action": "catalog", "search": "스타벅스", "limit": 20, "cursor": "..." }
//                                                → 에이콘 쿠폰 목록(마스터 키로 대신 조회)
//   { "action": "send", "order_id": "<uuid>" }   → 대기/실패 주문 발송(예치금 차감 → 알림톡/문자 요청)
//   { "action": "status", "order_id": "<uuid>" } → 발급 조회로 결과 확인(fulfilled/failed 로 반영 · 실패 시 예치금 환불)
//   { "action": "resend", "order_id": "<uuid>" } → 재발송(에이콘 재발송 API)
//   { "action": "account" }                      → (본사 원장 전용) 에이콘 계정 크레딧 잔액·사용량
//   { "action": "test", "phone": "01012345678", "coupon_id": "cpn_..." }
//                                                → (본사 원장 전용) 테스트 발송
//
// 에이콘 API 요약 (https://docs.aiconbiz.kr · Base https://api.aiconbiz.kr)
//   인증: Authorization: Basic base64(<key>:)
//   GET  /v1/coupons?search=&limit=&cursor=              쿠폰 카탈로그
//   POST /v1/coupons/issued/send/alimtalk                알림톡 발송 (실패 시 대체 문자 LMS)
//   POST /v1/coupons/issued/send/text                    문자 발송(LMS/MMS · 사용 신청 필요)
//   GET  /v1/coupons/issued?orderId=<uuid>               발급 조회(쿠폰·메시지 상태)
//   POST /v1/coupons/issued/resend                       재발송
//   GET  /v1/account/balance · /v1/account/usage         크레딧 잔액·사용량
//   공통: Idempotency-Key 헤더(UUID) · orderId 중복 시 409 COUPON_SEND_ORDER_ID_CONFLICT
//   발송은 비동기(202 Accepted) — 결과는 발급 조회로 확인(반영까지 최대 3분)
// =====================================================================

import { createClient, type SupabaseClient } from 'npm:@supabase/supabase-js@2.45.4';

const AICON_BASE = (Deno.env.get('AICON_API_BASE_URL') ?? 'https://api.aiconbiz.kr').replace(/\/+$/, '');
const AICON_KEY = (Deno.env.get('AICON_API_KEY') ?? '').trim();
const KEY_MODE: 'live' | 'test' | null = AICON_KEY.startsWith('live_sk_')
  ? 'live'
  : AICON_KEY.startsWith('test_sk_')
  ? 'test'
  : null;
const ALLOW_ORIGIN = Deno.env.get('AICON_ALLOW_ORIGIN') ?? '*';

const CORS = {
  'Access-Control-Allow-Origin': ALLOW_ORIGIN,
  'Access-Control-Allow-Headers': 'authorization, x-client-info, apikey, content-type',
  'Access-Control-Allow-Methods': 'POST, OPTIONS',
};

const UUID_RX = /^[0-9a-f-]{36}$/i;
const PHONE_RX = /^01[0-9]{8,9}$/;
const COUPON_RX = /^[A-Za-z0-9_-]{8,60}$/;

function json(body: Record<string, unknown>, status = 200): Response {
  return new Response(JSON.stringify(body), {
    status,
    headers: { ...CORS, 'Content-Type': 'application/json; charset=utf-8' },
  });
}

function digits(s: unknown): string {
  return String(s ?? '').replace(/[^0-9]/g, '');
}

function maskPhone(p: string): string {
  return p.length >= 7 ? p.slice(0, 3) + '****' + p.slice(-4) : '****';
}

type Settings = { is_enabled: boolean; send_mode: 'alimtalk' | 'text'; sender_name: string };
const DEFAULT_SETTINGS: Settings = { is_enabled: true, send_mode: 'alimtalk', sender_name: '몬스터월드' };

type AiconRes = { status: number; ok: boolean; body: any; text: string; networkError?: string };

async function aicon(
  method: string,
  path: string,
  opts?: { query?: Record<string, string | undefined>; body?: unknown; idempotencyKey?: string },
): Promise<AiconRes> {
  const url = new URL(AICON_BASE + path);
  if (opts?.query) {
    for (const [k, v] of Object.entries(opts.query)) {
      if (v !== undefined && v !== null && String(v) !== '') url.searchParams.set(k, String(v));
    }
  }
  const headers: Record<string, string> = {
    Authorization: 'Basic ' + btoa(AICON_KEY + ':'),
    Accept: 'application/json',
  };
  if (opts?.body !== undefined) headers['Content-Type'] = 'application/json';
  if (opts?.idempotencyKey) headers['Idempotency-Key'] = opts.idempotencyKey;
  try {
    const res = await fetch(url.toString(), {
      method,
      headers,
      body: opts?.body !== undefined ? JSON.stringify(opts.body) : undefined,
      signal: AbortSignal.timeout(15000),
    });
    const text = await res.text();
    let body: any = null;
    try {
      body = JSON.parse(text);
    } catch { /* JSON 이 아니면 text 로 처리 */ }
    return { status: res.status, ok: res.ok, body, text };
  } catch (e) {
    return {
      status: 0,
      ok: false,
      body: null,
      text: '',
      networkError: '에이콘 API 연결 실패: ' + String((e as Error)?.message ?? e).slice(0, 200),
    };
  }
}

/** 에이콘 오류 응답 → 사람이 읽을 짧은 문장 */
function errText(r: AiconRes): string {
  if (r.networkError) return r.networkError;
  const b = r.body ?? {};
  const msg = String(b.message ?? '').trim() || r.text.slice(0, 200) || 'HTTP ' + r.status;
  const code = b.code ? ` (code ${b.code})` : '';
  return `에이콘 응답: ${msg}${code}`.slice(0, 300);
}

/** 주문에서 쿠폰 정보 스냅샷을 읽고, 비어 있으면 상품에서 채웁니다. */
async function orderCoupon(admin: SupabaseClient, order: any): Promise<{ couponId: string; price: number; purchase: number }> {
  let couponId = String(order.aicon_coupon_id ?? '').trim();
  let price = Number(order.aicon_price ?? NaN);
  let purchase = Number(order.aicon_purchase_price ?? NaN);
  if ((!couponId || Number.isNaN(price) || Number.isNaN(purchase)) && order.item_id) {
    const { data: item } = await admin
      .from('mw_reward_items')
      .select('aicon_coupon_id, aicon_price, aicon_purchase_price')
      .eq('id', order.item_id)
      .maybeSingle();
    if (item) {
      if (!couponId) couponId = String(item.aicon_coupon_id ?? '').trim();
      if (Number.isNaN(price)) price = Number(item.aicon_price ?? 0);
      if (Number.isNaN(purchase)) purchase = Number(item.aicon_purchase_price ?? item.aicon_price ?? 0);
    }
  }
  if (Number.isNaN(price)) price = 0;
  if (Number.isNaN(purchase)) purchase = price;
  return { couponId, price, purchase };
}

function buildSendBody(order: any, settings: Settings, couponId: string, phone: string, orderId: string, name: string) {
  const body: any = {
    couponId,
    orderId,
    receiver: { phone, name: String(name ?? '').slice(0, 20) || undefined },
  };
  if (settings.send_mode === 'text') {
    body.message = {
      type: 'LMS',
      title: '몬스터월드 보상',
      content: `${String(order.item_title ?? '보상').slice(0, 40)} — 몬스터월드 보상으로 보내드립니다.`,
    };
  } else {
    body.message = { reservedVariables: { senderName: String(settings.sender_name ?? '몬스터월드').slice(0, 80) } };
  }
  return body;
}

function sendPath(settings: Settings): string {
  return settings.send_mode === 'text' ? '/v1/coupons/issued/send/text' : '/v1/coupons/issued/send/alimtalk';
}

type SyncResult = { status: string; couponStatus: string; messageStatus: string; error: string | null; viewUrl: string | null; sentAt: string | null };

/** 발급 조회 응답을 주문에 반영합니다. 실패면 예치금을 되돌립니다. */
async function syncFromIssued(admin: SupabaseClient, order: any, iss: any): Promise<SyncResult> {
  const cs = String(iss?.coupon?.status ?? '').toUpperCase();
  const ms = String(iss?.message?.status ?? '').toUpperCase();
  const sent = ms === 'SENT' || ms === 'RESENT';
  const failed = ms === 'FAILED' || cs === 'CANCELED' || cs === 'FAIL';
  const now = new Date().toISOString();
  const viewUrl = iss?.couponViewUrl ?? order.aicon_view_url ?? null;

  const patch: Record<string, unknown> = {
    aicon_issuance_id: iss?.id ?? order.aicon_issuance_id ?? null,
    aicon_order_number: iss?.orderNumber ?? order.aicon_order_number ?? null,
    aicon_coupon_status: cs || null,
    aicon_message_status: ms || null,
    aicon_view_url: viewUrl,
    updated_at: now,
  };

  let status = order.status as string;
  let error: string | null = null;
  let sentAt: string | null = iss?.message?.sentAt ?? null;

  if (sent) {
    status = 'fulfilled';
    patch.status = 'fulfilled';
    patch.fulfilled_at = sentAt || now;
    patch.error_message = null;
  } else if (failed) {
    status = 'failed';
    const reason = String(iss?.message?.reason ?? iss?.coupon?.reason ?? '발송에 실패했습니다.').slice(0, 220);
    error = `에이콘 발송 실패: ${reason}`.slice(0, 300);
    patch.status = 'failed';
    patch.error_message = error;
  } else if (order.status !== 'fulfilled' && order.status !== 'cancelled') {
    status = 'processing';
    patch.status = 'processing';
  }

  await admin.from('mw_reward_orders').update(patch).eq('id', order.id);

  if (status === 'failed' && order.deposit_status === 'charged') {
    await admin.rpc('mw_aicon_credit_refund', {
      p_academy: order.academy_id,
      p_order: order.id,
      p_note: '에이콘 발송 실패 환불',
    });
  }

  return { status, couponStatus: cs, messageStatus: ms, error, viewUrl, sentAt };
}

async function markOrderFailed(admin: SupabaseClient, orderId: string, error: string) {
  await admin
    .from('mw_reward_orders')
    .update({ status: 'failed', updated_at: new Date().toISOString(), error_message: error.slice(0, 300) })
    .eq('id', orderId)
    .in('status', ['pending', 'processing', 'failed']);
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

  // 1) 요청자 확인 — 선생님(teacher, active) 계정만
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

  let payload: any;
  try {
    payload = await req.json();
  } catch {
    return json({ ok: false, error: '요청 본문이 올바르지 않습니다.' }, 400);
  }
  const action = String(payload?.action ?? (payload?.order_id ? 'send' : '')).trim().toLowerCase();

  // 발송 설정(비밀값 아님)
  const { data: settingsRow } = await admin
    .from('mw_aicon_settings')
    .select('is_enabled, send_mode, sender_name')
    .eq('id', 1)
    .maybeSingle();
  const settings: Settings = {
    is_enabled: settingsRow?.is_enabled ?? DEFAULT_SETTINGS.is_enabled,
    send_mode: settingsRow?.send_mode === 'text' ? 'text' : 'alimtalk',
    sender_name: settingsRow?.sender_name ?? DEFAULT_SETTINGS.sender_name,
  };

  const isOwner = async (): Promise<boolean> => {
    if (!profile.is_admin) return false;
    const { data: ac } = await admin.from('mw_academies').select('is_owner').eq('id', profile.academy_id).maybeSingle();
    return !!ac?.is_owner;
  };

  // ---------------------------------------------------------------
  // ⓐ info — 연결 상태(키 설정 여부·모드·발송 설정)
  // ---------------------------------------------------------------
  if (action === 'info') {
    return json({ ok: true, configured: !!AICON_KEY, mode: KEY_MODE, settings });
  }

  if (!AICON_KEY || !KEY_MODE) {
    if (action === 'test' || action === 'account' || action === 'catalog' || action === 'send' || action === 'status' || action === 'resend') {
      return json({
        ok: false,
        error: '에이콘 API 키가 Edge Function 시크릿(AICON_API_KEY)에 설정되지 않았습니다. 운영사(본사)에 문의해 주세요.',
      }, 500);
    }
    return json({ ok: false, error: '알 수 없는 요청입니다.' }, 400);
  }

  // ---------------------------------------------------------------
  // ⓑ catalog — 에이콘 쿠폰 카탈로그(마스터 키로 대신 조회)
  // ---------------------------------------------------------------
  if (action === 'catalog') {
    const search = String(payload?.search ?? '').trim().slice(0, 100);
    const brandId = String(payload?.brandId ?? '').trim().slice(0, 80);
    const categoryId = String(payload?.categoryId ?? '').trim().slice(0, 80);
    const cursor = String(payload?.cursor ?? '').trim().slice(0, 500);
    let limit = Number(payload?.limit ?? 20);
    if (!Number.isFinite(limit)) limit = 20;
    limit = Math.max(1, Math.min(50, Math.round(limit)));

    const r = await aicon('GET', '/v1/coupons', { query: { search, brandId, categoryId, cursor, limit: String(limit) } });
    if (!r.ok) return json({ ok: false, error: errText(r), code: r.body?.code ?? null }, 502);
    const items = Array.isArray(r.body?.items) ? r.body.items : [];
    return json({
      ok: true,
      mode: KEY_MODE,
      items: items.map((it: any) => ({
        couponId: it.couponId, name: it.name, brandId: it.brandId, brandName: it.brandName, type: it.type,
        imageUrl: it.imageUrl ?? null, price: it.price, purchasePrice: it.purchasePrice, discountRate: it.discountRate ?? 0,
        validityDays: it.validityDays, capabilities: it.capabilities ?? [], notice: String(it.notice ?? '').slice(0, 400),
        messageConstraint: it.messageConstraint ?? null,
      })),
      nextCursor: r.body?.nextCursor ?? null,
    });
  }

  // ---------------------------------------------------------------
  // ⓒ account — 에이콘 계정 크레딧 잔액·사용량 (본사 원장 전용)
  // ---------------------------------------------------------------
  if (action === 'account') {
    if (!(await isOwner())) return json({ ok: false, error: '본사 원장 계정에서만 에이콘 계정 잔액을 볼 수 있습니다.' }, 403);
    const [bal, usage] = await Promise.all([
      aicon('GET', '/v1/account/balance'),
      aicon('GET', '/v1/account/usage'),
    ]);
    if (!bal.ok) return json({ ok: false, error: errText(bal), code: bal.body?.code ?? null }, 502);
    return json({
      ok: true,
      mode: KEY_MODE,
      balance: { balance: bal.body?.balance ?? 0, totalCharged: bal.body?.totalCharged ?? 0, totalConsumed: bal.body?.totalConsumed ?? 0 },
      usage: usage.ok ? usage.body : null,
    });
  }

  // ---------------------------------------------------------------
  // ⓓ test — 테스트 발송 (본사 원장 전용 · 키 모드 그대로 · 테스트 키면 실제 발송 없음)
  // ---------------------------------------------------------------
  if (action === 'test') {
    if (!(await isOwner())) return json({ ok: false, error: '테스트 발송은 본사 원장 계정에서만 할 수 있습니다.' }, 403);
    const phone = digits(payload?.phone);
    const couponId = String(payload?.coupon_id ?? '').trim();
    if (!PHONE_RX.test(phone)) return json({ ok: false, error: '휴대폰 번호를 확인해 주세요. (예: 01012345678)' }, 200);
    if (!COUPON_RX.test(couponId)) return json({ ok: false, error: '에이콘 쿠폰을 골라 주세요.' }, 200);
    const testOrderId = 'TEST-' + crypto.randomUUID();
    const body = buildSendBody({ item_title: '테스트 보상' }, settings, couponId, phone, testOrderId, '테스트');
    const r = await aicon('POST', sendPath(settings), { body, idempotencyKey: testOrderId });
    console.log('aicon test', { academy: profile.academy_id, ok: r.ok, status: r.status, mode: KEY_MODE });
    if (r.ok && r.body?.issuanceId) {
      return json({
        ok: true, test: true, mode: KEY_MODE, issuance_id: r.body.issuanceId, order_number: r.body.orderNumber ?? null,
        message: KEY_MODE === 'test' ? '테스트 키 · 실제 발송·크레딧 차감 없음' : '라이브 키 · 실제로 발송됩니다',
      });
    }
    return json({ ok: false, mode: KEY_MODE, code: r.body?.code ?? null, error: errText(r) });
  }

  // ---------------------------------------------------------------
  // 이하 주문 관련(send · status · resend)
  // ---------------------------------------------------------------
  if (!['send', 'status', 'resend'].includes(action)) return json({ ok: false, error: '알 수 없는 요청입니다.' }, 400);

  const orderId = String(payload?.order_id ?? '').trim();
  if (!UUID_RX.test(orderId)) return json({ ok: false, error: '주문 번호가 올바르지 않습니다.' }, 400);

  const { data: order } = await admin.from('mw_reward_orders').select('*').eq('id', orderId).maybeSingle();
  if (!order || order.academy_id !== profile.academy_id) return json({ ok: false, error: '주문을 찾을 수 없습니다.' }, 404);
  if (order.reward_type !== 'aicon') return json({ ok: false, error: '에이콘 쿠폰 주문이 아닙니다.' }, 400);

  // ⓔ status — 발급 조회로 결과 확인
  if (action === 'status') {
    const r = await aicon('GET', '/v1/coupons/issued', { query: { orderId: order.id } });
    if (!r.ok) {
      if (r.status === 404) return json({ ok: false, error: '에이콘에서 발급 기록을 찾지 못했습니다. 아직 발송 요청 전일 수 있습니다.' }, 404);
      return json({ ok: false, error: errText(r) }, 502);
    }
    const res = await syncFromIssued(admin, order, r.body);
    console.log('aicon status', { order: order.id, academy: profile.academy_id, status: res.status, cs: res.couponStatus, ms: res.messageStatus });
    return json({
      ok: true, order_id: order.id, status: res.status, coupon_status: res.couponStatus, message_status: res.messageStatus,
      view_url: res.viewUrl, sent_at: res.sentAt, error: res.error,
    });
  }

  // ⓕ resend — 재발송
  if (action === 'resend') {
    if (!['processing', 'fulfilled'].includes(order.status)) {
      return json({ ok: false, error: '발송된 주문만 재발송할 수 있습니다.' }, 409);
    }
    const r = await aicon('POST', '/v1/coupons/issued/resend', { body: { orderId: order.id } });
    if (!r.ok) return json({ ok: false, error: errText(r), code: r.body?.code ?? null }, 502);
    await admin.from('mw_reward_orders').update({ aicon_message_status: 'RESENT', updated_at: new Date().toISOString() }).eq('id', order.id);
    return json({ ok: true, order_id: order.id, resent_at: r.body?.resentAt ?? null });
  }

  // ⓖ send — 주문 발송(예치금 원자적 차감 → 에이콘 발송 요청)
  if (order.status === 'processing') {
    return json({ ok: false, status: 'processing', error: '이미 발송 요청된 주문입니다. [발송 결과 확인]을 눌러 주세요.' }, 409);
  }
  if (!['pending', 'failed'].includes(order.status)) {
    return json({ ok: false, error: '대기 중인 주문만 발송할 수 있습니다. (지금 상태: ' + order.status + ')' }, 409);
  }
  if (!settings.is_enabled) {
    return json({ ok: false, error: '에이콘 기프티콘 발송이 꺼져 있습니다. 본사에 문의해 주세요.' }, 400);
  }

  const phone = digits(order.recipient_phone);
  if (!PHONE_RX.test(phone)) {
    await markOrderFailed(admin, order.id, '수신 휴대폰 번호가 없거나 올바르지 않습니다.');
    return json({ ok: false, status: 'failed', error: '수신 휴대폰 번호가 없거나 올바르지 않습니다.' }, 400);
  }
  const cpn = await orderCoupon(admin, order);
  if (!cpn.couponId || !COUPON_RX.test(cpn.couponId)) {
    await markOrderFailed(admin, order.id, '상품에 에이콘 쿠폰이 연결되어 있지 않습니다.');
    return json({ ok: false, status: 'failed', error: '상품에 에이콘 쿠폰이 연결되어 있지 않습니다.' }, 400);
  }

  // 예치금 차감 — 라이브 키일 때만. (주문 행 잠금 + 잔액 확인을 SQL 한 트랜잭션으로)
  let charged = 0;
  let depBalance: number | null = null;
  if (KEY_MODE === 'live') {
    const amount = Math.max(0, Math.round(cpn.purchase || 0));
    const { data: take, error: takeErr } = await admin.rpc('mw_aicon_credit_take', {
      p_academy: profile.academy_id,
      p_amount: amount,
      p_order: order.id,
      p_note: `${String(order.item_title ?? '').slice(0, 60)} · ${String(order.student_name ?? '').slice(0, 20)}`,
    });
    if (takeErr) {
      console.log('aicon credit take error', { order: order.id, academy: profile.academy_id, error: String(takeErr.message || takeErr).slice(0, 200) });
      return json({ ok: false, error: '예치금 차감 처리에 실패했습니다. 잠시 후 다시 시도해 주세요.' }, 500);
    }
    if (!take?.ok) {
      const bal = Number(take?.balance ?? 0);
      const need = Number(take?.need ?? amount);
      const msg = `학원 기프티콘 예치금이 부족합니다. (잔액 ${bal.toLocaleString()}원 / 필요 ${need.toLocaleString()}원) 본사에 충전을 요청해 주세요.`;
      await markOrderFailed(admin, order.id, msg);
      return json({ ok: false, status: 'failed', code: 'INSUFFICIENT_DEPOSIT', error: msg, balance: bal, need }, 402);
    }
    charged = Number(take?.charged ?? 0);
    depBalance = take?.balance !== undefined && take?.balance !== null ? Number(take.balance) : null;
  } else {
    // 테스트 키: 실제 결제 없음 → 예치금 원장을 움직이지 않고 테스트 표시만 남깁니다.
    await admin.from('mw_reward_orders').update({ deposit_status: 'test', deposit_charged: 0, updated_at: new Date().toISOString() }).eq('id', order.id);
  }

  const body = buildSendBody(order, settings, cpn.couponId, phone, order.id, order.student_name ?? '');
  // 주문 id 를 orderId · Idempotency-Key 로 함께 보내 중복 발송을 막습니다(같은 요청 재시도 시 저장된 응답 그대로).
  const r = await aicon('POST', sendPath(settings), { body, idempotencyKey: order.id });

  // 202 Accepted → processing. 409(이미 사용된 orderId) → 기존 발급 기록으로 맞춥니다.
  let accepted: { issuanceId?: string; orderNumber?: string } | null = null;
  if (r.status === 202 || (r.ok && r.body?.issuanceId)) {
    accepted = { issuanceId: r.body?.issuanceId, orderNumber: r.body?.orderNumber };
  } else if (r.status === 409 && r.body?.code === 'COUPON_SEND_ORDER_ID_CONFLICT') {
    const rec = await aicon('GET', '/v1/coupons/issued', { query: { orderId: order.id } });
    if (rec.ok && rec.body?.id) {
      const res = await syncFromIssued(admin, order, rec.body);
      console.log('aicon send reconciled', { order: order.id, academy: profile.academy_id, status: res.status });
      return json({
        ok: res.status === 'fulfilled', order_id: order.id, status: res.status, reconciled: true,
        issuance_id: rec.body.id, coupon_status: res.couponStatus, message_status: res.messageStatus,
        error: res.error, mode: KEY_MODE, deposit: KEY_MODE === 'live' ? { charged, balance: depBalance } : { charged: 0, test: true },
      });
    }
    accepted = null;
  }

  if (accepted) {
    const now = new Date().toISOString();
    await admin
      .from('mw_reward_orders')
      .update({
        status: 'processing',
        aicon_issuance_id: accepted.issuanceId ?? order.aicon_issuance_id ?? null,
        aicon_order_number: accepted.orderNumber ?? order.aicon_order_number ?? null,
        aicon_coupon_status: 'PENDING',
        aicon_message_status: 'PENDING',
        error_message: null,
        updated_at: now,
      })
      .eq('id', order.id)
      .in('status', ['pending', 'failed']);
    console.log('aicon send accepted', { order: order.id, academy: profile.academy_id, mode: KEY_MODE, phone: maskPhone(phone) });
    return json({
      ok: true, order_id: order.id, status: 'processing',
      issuance_id: accepted.issuanceId ?? null, order_number: accepted.orderNumber ?? null,
      mode: KEY_MODE, deposit: KEY_MODE === 'live' ? { charged, balance: depBalance } : { charged: 0, test: true },
    });
  }

  // 실패 → 예치금 되돌리기 + 주문 실패 표시
  if (KEY_MODE === 'live' && charged > 0) {
    await admin.rpc('mw_aicon_credit_refund', { p_academy: profile.academy_id, p_order: order.id, p_note: '에이콘 발송 요청 실패 환불' });
  }
  const errMsg = errText(r);
  await markOrderFailed(admin, order.id, errMsg);
  console.log('aicon send failed', { order: order.id, academy: profile.academy_id, status: r.status, code: r.body?.code ?? null });
  return json({
    ok: false, order_id: order.id, status: 'failed', code: r.body?.code ?? null,
    message: r.body?.message ?? null, error: errMsg, mode: KEY_MODE,
  });
});
