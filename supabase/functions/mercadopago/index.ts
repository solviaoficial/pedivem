// Pedivem · mensalidade pelo Mercado Pago
// Ações (POST JSON, dono logado: Authorization: Bearer <jwt>):
//   {action:"status"}       -> situação: Pix em aberto, assinatura no cartão, ambiente (teste/produção)
//   {action:"pix"}          -> gera (ou reaproveita) o Pix do mês: R$ 95, QR Code + copia e cola
//   {action:"card"}         -> cria a assinatura no cartão (R$ 110/mês) e devolve o link seguro do Mercado Pago
//   {action:"card_cancel"}  -> cancela a assinatura no cartão
// Avisos do Mercado Pago (webhook): POST com ?type=...&data.id=... ou corpo {type, data:{id}}
//   Nunca confia no aviso: sempre busca o pagamento no Mercado Pago antes de liberar o plano.
import { createClient } from "npm:@supabase/supabase-js@2.45.4";

const TOKEN = Deno.env.get("MP_ACCESS_TOKEN") ?? "";
const HOOK_SECRET = Deno.env.get("MP_WEBHOOK_SECRET") ?? "";   // opcional: confere a assinatura x-signature
const API = "https://api.mercadopago.com";
const PRICE = { pix: 95, card: 110 } as const;
const SB_URL = Deno.env.get("SUPABASE_URL")!;
const SITE = Deno.env.get("SITE_URL") ?? "https://pedivem.solviaoficial.com/app/";
function serviceKey() {
  try { const j = JSON.parse(Deno.env.get("SUPABASE_SECRET_KEYS") ?? "{}"); const v = j.default ?? Object.values(j)[0]; if (v) return String(v); } catch { /* chave antiga */ }
  return Deno.env.get("SUPABASE_SERVICE_ROLE_KEY")!;
}
const admin = createClient(SB_URL, serviceKey(), { auth: { persistSession: false } });
const HOOK_URL = `${SB_URL}/functions/v1/mercadopago`;
const TEST_PAYER = (Deno.env.get("MP_TEST_PAYER_EMAIL") ?? "").trim();   // opcional: e-mail do comprador de teste
// Em teste, o pagador precisa ser um comprador de teste; usar o e-mail real do dono gera "Unauthorized use of live credentials".
async function payerEmail(user: any, k: any) {
  if ((await ambiente()) !== "teste") return user.email;
  return TEST_PAYER || `test_user_${String(k.id).replace(/-/g, "").slice(0, 10)}@testuser.com`;
}

const CORS = {
  "Access-Control-Allow-Origin": "*",
  "Access-Control-Allow-Headers": "authorization, x-client-info, apikey, content-type",
  "Access-Control-Allow-Methods": "GET, POST, OPTIONS",
};
const json = (b: unknown, s = 200) => new Response(JSON.stringify(b), { status: s, headers: { ...CORS, "Content-Type": "application/json" } });
const UUID = /^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$/i;

async function mp(path: string, init: RequestInit = {}) {
  const r = await fetch(API + path, { ...init, headers: { Authorization: `Bearer ${TOKEN}`, "Content-Type": "application/json", ...(init.headers ?? {}) } });
  const t = await r.text();
  let j: any = null; try { j = t ? JSON.parse(t) : null; } catch { /* texto */ }
  if (!r.ok) {
    const cause = j?.cause?.[0]?.description || j?.message || t || `erro ${r.status}`;
    const e = new Error(String(cause)); (e as any).status = r.status; (e as any).raw = `${init.method ?? "GET"} ${path.replace(/\d{6,}/g, "#")} -> ${r.status} ${t.slice(0, 1500)}`; throw e;
  }
  return j;
}

// teste x produção: a conta de teste do Mercado Pago vem marcada como "test_user"
let AMB: string | null = null;
async function ambiente() {
  if (AMB) return AMB;
  try { const me = await mp("/users/me"); AMB = (me?.tags ?? []).includes("test_user") || /^TEST/i.test(TOKEN) || /^TESTUSER/i.test(me?.nickname ?? "") ? "teste" : "producao"; }
  catch { AMB = /^TEST/i.test(TOKEN) ? "teste" : "desconhecido"; }
  return AMB;
}

async function ownerKiosk(req: Request) {
  const jwt = (req.headers.get("Authorization") ?? "").replace(/^Bearer\s+/i, "");
  if (!jwt) return null;
  const { data: { user } } = await admin.auth.getUser(jwt);
  if (!user) return null;
  const { data } = await admin.from("kiosks").select("*").eq("owner_id", user.id).order("created_at").limit(1);
  return data?.[0] ? { k: data[0], user } : null;
}

function pixView(p: any) {
  const td = p?.point_of_interaction?.transaction_data ?? {};
  return { id: String(p.id), status: p.status, value: p.transaction_amount, qr: td.qr_code ?? null, qr64: td.qr_code_base64 ?? null, url: td.ticket_url ?? null, expires: p.date_of_expiration ?? null };
}
const minutesLeft = (iso: string | null) => iso ? (new Date(iso).getTime() - Date.now()) / 60000 : 0;

// ---------- avisos do Mercado Pago ----------
async function validSignature(req: Request, url: URL, dataId: string) {
  if (!HOOK_SECRET) return true;                       // sem segredo configurado: a segurança vem de reconsultar o pagamento
  const sig = req.headers.get("x-signature") ?? "", rid = req.headers.get("x-request-id") ?? "";
  const parts = Object.fromEntries(sig.split(",").map((s) => s.trim().split("=").map((x) => x.trim())));
  if (!parts.ts || !parts.v1) return false;
  const id = /^[a-z0-9]+$/i.test(dataId) ? dataId.toLowerCase() : dataId;
  const manifest = `id:${id};request-id:${rid};ts:${parts.ts};`;
  const key = await crypto.subtle.importKey("raw", new TextEncoder().encode(HOOK_SECRET), { name: "HMAC", hash: "SHA-256" }, false, ["sign"]);
  const mac = [...new Uint8Array(await crypto.subtle.sign("HMAC", key, new TextEncoder().encode(manifest)))].map((b) => b.toString(16).padStart(2, "0")).join("");
  if (mac.length !== parts.v1.length) return false;
  let d = 0; for (let i = 0; i < mac.length; i++) d |= mac.charCodeAt(i) ^ parts.v1.charCodeAt(i);
  return d === 0;
}

async function applyPayment(p: any, kioskId: string | null) {
  if (!kioskId || !UUID.test(kioskId)) return "sem_quiosque";
  const method = p.payment_method_id === "pix" ? "pix" : "card";
  if (p.status === "approved") {
    if (Number(p.transaction_amount) < PRICE.pix) return "valor_menor";
    const { error } = await admin.rpc("pv_apply_payment", { p_payment: String(p.id), p_kiosk: kioskId, p_amount: p.transaction_amount, p_method: method });
    if (error) throw error;
    return "liberado";
  }
  if (["refunded", "charged_back"].includes(p.status)) {
    const { data: was } = await admin.from("billing_payments").select("payment_id").eq("provider", "mercadopago").eq("payment_id", String(p.id)).maybeSingle();
    if (was) {
      await admin.from("billing_payments").update({ status: p.status }).eq("provider", "mercadopago").eq("payment_id", String(p.id));
      await admin.from("kiosks").update({ plan_status: "past_due", paid_until: new Date().toISOString() }).eq("id", kioskId);
      return "estornado";
    }
  }
  return "ignorado";
}

async function handleNotice(req: Request, url: URL) {
  const body = await req.json().catch(() => ({}));
  const type = String(url.searchParams.get("type") ?? url.searchParams.get("topic") ?? body.type ?? body.topic ?? "");
  const id = String(url.searchParams.get("data.id") ?? url.searchParams.get("id") ?? body?.data?.id ?? "");
  if (!type || !id || !/^[A-Za-z0-9_-]{1,64}$/.test(id)) return json({ ok: true, ignored: "sem_id" });
  if (!(await validSignature(req, url, id))) return json({ error: "forbidden" }, 401);
  try {
    if (type === "payment") {
      const p = await mp(`/v1/payments/${id}`);
      let kioskId = p.external_reference ?? p.metadata?.kiosk_id ?? null;
      if (!kioskId && p.metadata?.preapproval_id) {
        const pre = await mp(`/preapproval/${p.metadata.preapproval_id}`).catch(() => null);
        kioskId = pre?.external_reference ?? null;
      }
      return json({ ok: true, result: await applyPayment(p, kioskId) });
    }
    if (type === "subscription_authorized_payment") {
      const ap = await mp(`/authorized_payments/${id}`);
      const pre = ap.preapproval_id ? await mp(`/preapproval/${ap.preapproval_id}`) : null;
      if (!ap.payment?.id) return json({ ok: true, ignored: "sem_pagamento" });
      const p = await mp(`/v1/payments/${ap.payment.id}`);
      return json({ ok: true, result: await applyPayment(p, pre?.external_reference ?? ap.external_reference ?? null) });
    }
    if (type === "subscription_preapproval" || type === "preapproval") {
      const pre = await mp(`/preapproval/${id}`);
      const kioskId = pre.external_reference;
      if (!kioskId || !UUID.test(kioskId)) return json({ ok: true, ignored: "sem_quiosque" });
      if (pre.status === "authorized") await admin.from("kiosks").update({ mp_preapproval_id: pre.id, billing_method: "card" }).eq("id", kioskId);
      if (pre.status === "cancelled") await admin.from("kiosks").update({ mp_preapproval_id: null }).eq("id", kioskId).eq("mp_preapproval_id", pre.id);
      return json({ ok: true, status: pre.status });
    }
    return json({ ok: true, ignored: type });
  } catch (e) {
    // 5xx faz o Mercado Pago tentar de novo mais tarde
    return json({ error: (e as Error).message }, (e as any).status === 404 ? 200 : 500);
  }
}

// ---------- ações do dono ----------
async function status(k: any) {
  const out: any = { ambiente: await ambiente(), pix: null, card: null };
  if (k.mp_pix_payment_id) {
    const p = await mp(`/v1/payments/${k.mp_pix_payment_id}`).catch(() => null);
    if (p && p.status === "approved") await applyPayment(p, k.id);
    if (p && p.status === "pending" && minutesLeft(p.date_of_expiration) > 5) out.pix = pixView(p);
  }
  if (k.mp_preapproval_id) {
    const pre = await mp(`/preapproval/${k.mp_preapproval_id}`).catch(() => null);
    if (pre) out.card = { id: pre.id, status: pre.status, url: pre.init_point ?? null, next: pre.next_payment_date ?? null };
  }
  return out;
}

async function createPix(k: any, user: any) {
  if (k.mp_pix_payment_id) {
    const old = await mp(`/v1/payments/${k.mp_pix_payment_id}`).catch(() => null);
    if (old?.status === "pending" && minutesLeft(old.date_of_expiration) > 30) return pixView(old);
  }
  const exp = new Date(Date.now() + 3 * 86400000).toISOString().replace("Z", "-00:00");
  const p = await mp("/v1/payments", {
    method: "POST",
    headers: { "X-Idempotency-Key": crypto.randomUUID() },
    body: JSON.stringify({
      transaction_amount: PRICE.pix,
      description: `Pedivem · ${k.name} · mensalidade (Pix)`,
      payment_method_id: "pix",
      external_reference: k.id,
      notification_url: HOOK_URL,
      date_of_expiration: exp,
      metadata: { kiosk_id: k.id },
      payer: { email: await payerEmail(user, k) },
    }),
  });
  await admin.from("kiosks").update({ mp_pix_payment_id: String(p.id) }).eq("id", k.id);
  return pixView(p);
}

async function createCard(k: any, user: any) {
  if (k.mp_preapproval_id) {
    const old = await mp(`/preapproval/${k.mp_preapproval_id}`).catch(() => null);
    if (old?.status === "authorized") return { id: old.id, status: old.status, url: null, already: true };
    if (old?.status === "pending" && old.init_point) return { id: old.id, status: old.status, url: old.init_point };
  }
  if ((await ambiente()) === "teste" && !TEST_PAYER) throw new Error("Para testar o cartão no modo de teste, cadastre no Supabase o segredo MP_TEST_PAYER_EMAIL com o e-mail de um comprador de teste do Mercado Pago.");
  const trialLeft = k.plan_status === "trial" && new Date(k.trial_ends_at) > new Date();
  const paidLeft = k.paid_until && new Date(k.paid_until) > new Date();
  const start = paidLeft ? new Date(k.paid_until) : trialLeft ? new Date(k.trial_ends_at) : null;
  const pre = await mp("/preapproval", {
    method: "POST",
    body: JSON.stringify({
      reason: `Pedivem · ${k.name} · mensalidade (cartão)`,
      external_reference: k.id,
      payer_email: await payerEmail(user, k),
      back_url: SITE + "#assinatura",
      status: "pending",
      auto_recurring: { frequency: 1, frequency_type: "months", transaction_amount: PRICE.card, currency_id: "BRL", ...(start ? { start_date: start.toISOString() } : {}) },
    }),
  });
  await admin.from("kiosks").update({ mp_preapproval_id: pre.id }).eq("id", k.id);
  return { id: pre.id, status: pre.status, url: pre.init_point };
}

const FRIENDLY: [RegExp, string][] = [
  [/live credentials/i, "O Mercado Pago recusou esta chave de teste para Pix. Use as credenciais de um vendedor de teste ou a chave de produção."],
  [/MP_TEST_PAYER_EMAIL/, "Para testar o cartão no modo de teste, cadastre no Supabase o segredo MP_TEST_PAYER_EMAIL com o e-mail de um comprador de teste do Mercado Pago."],
  [/user bad request/i, "O Mercado Pago não aceitou o pagador. No modo de teste, o e-mail precisa ser de um comprador de teste que exista na sua conta."],
  [/payer.*collector|collector.*payer|same user/i, "O e-mail do pagador não pode ser o mesmo da conta que recebe. Em modo de teste, use um comprador de teste do Mercado Pago."],
  [/test user|real or test/i, "Em modo de teste, o pagamento precisa ser feito com um usuário comprador de teste do Mercado Pago."],
  [/invalid.*token|unauthorized|401/i, "A chave do Mercado Pago não foi aceita. Confira o MP_ACCESS_TOKEN no Supabase."],
];
const friendly = (m: string) => (FRIENDLY.find(([r]) => r.test(m))?.[1]) ?? `Mercado Pago: ${m}`;

Deno.serve(async (req) => {
  if (req.method === "OPTIONS") return new Response("ok", { headers: CORS });
  const url = new URL(req.url);
  if (req.method === "GET") return json({ ok: !!TOKEN, ambiente: TOKEN ? await ambiente() : "sem_chave" });
  if (req.method !== "POST") return json({ error: "method" }, 405);
  // aviso do Mercado Pago (não tem login de usuário)
  if (!req.headers.get("Authorization") || url.searchParams.has("type") || url.searchParams.has("topic") || url.searchParams.has("data.id")) {
    if (!TOKEN) return json({ ok: false, error: "sem_chave" }, 503);
    return handleNotice(req, url);
  }
  if (!TOKEN) return json({ error: "Falta configurar a chave do Mercado Pago (MP_ACCESS_TOKEN)." }, 500);
  const body = await req.json().catch(() => ({}));
  const o = await ownerKiosk(req);
  if (!o) return json({ error: "Entre na sua conta de novo." }, 401);
  const { k, user } = o;
  try {
    if (body.action === "status") return json(await status(k));
    if (body.action === "pix") return json({ ambiente: await ambiente(), pix: await createPix(k, user) });
    if (body.action === "card") return json({ ambiente: await ambiente(), card: await createCard(k, user) });
    if (body.action === "card_cancel") {
      if (k.mp_preapproval_id) await mp(`/preapproval/${k.mp_preapproval_id}`, { method: "PUT", body: JSON.stringify({ status: "cancelled" }) }).catch(() => null);
      await admin.from("kiosks").update({ mp_preapproval_id: null }).eq("id", k.id);
      return json({ ok: true });
    }
    return json({ error: "ação desconhecida" }, 400);
  } catch (e) {
    console.error("mp_erro", body.action, (e as any).raw ?? (e as Error).message);
    return json({ error: friendly((e as Error).message) }, 400);
  }
});
