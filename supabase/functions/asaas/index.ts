// Pedivem · cobrança da assinatura pelo Asaas
// Ações (POST JSON):
//   {action:"subscribe", method:"pix"|"card", name, cpfCnpj, email?, phone?}  -> dono logado (Authorization: Bearer <jwt>)
//   {action:"status"}                                                        -> dono logado: link da cobrança em aberto
//   {action:"setup_webhook"}                                                 -> registra o webhook no Asaas (dono logado)
// Webhook do Asaas: POST com header asaas-access-token
import { createClient } from "npm:@supabase/supabase-js@2.45.4";

const KEY = Deno.env.get("ASAAS_API_KEY") ?? "";
const BASE = Deno.env.get("ASAAS_BASE") ?? (KEY.startsWith("$aact_prod_") ? "https://api.asaas.com/v3" : "https://api-sandbox.asaas.com/v3");
const PRICE = { pix: 95, card: 110 } as const;
const AMBIENTE = BASE.includes("sandbox") ? "teste" : "producao";   // chave $aact_hmlg_ = teste (QR Code não vale em banco real)
const SB_URL = Deno.env.get("SUPABASE_URL")!;
function serviceKey() {
  try { const j = JSON.parse(Deno.env.get("SUPABASE_SECRET_KEYS") ?? "{}"); const v = j.default ?? Object.values(j)[0]; if (v) return String(v); } catch { /* chave antiga */ }
  return Deno.env.get("SUPABASE_SERVICE_ROLE_KEY")!;
}
const admin = createClient(SB_URL, serviceKey(), { auth: { persistSession: false } });

const CORS = {
  "Access-Control-Allow-Origin": "*",
  "Access-Control-Allow-Headers": "authorization, x-client-info, apikey, content-type",
  "Access-Control-Allow-Methods": "GET, POST, OPTIONS",
};
const json = (b: unknown, s = 200) => new Response(JSON.stringify(b), { status: s, headers: { ...CORS, "Content-Type": "application/json" } });

async function hookToken() {
  const d = await crypto.subtle.digest("SHA-256", new TextEncoder().encode("pedivem-webhook:" + KEY));
  return [...new Uint8Array(d)].map((b) => b.toString(16).padStart(2, "0")).join("").slice(0, 40);
}
async function asaas(path: string, init: RequestInit = {}) {
  const r = await fetch(BASE + path, { ...init, headers: { "Content-Type": "application/json", "User-Agent": "Pedivem", access_token: KEY, ...(init.headers ?? {}) } });
  const t = await r.text();
  let b: any; try { b = JSON.parse(t); } catch { b = { raw: t }; }
  if (!r.ok) throw new Error((b?.errors?.[0]?.description) || `Asaas ${r.status}`);
  return b;
}
const today = () => new Date(Date.now() - 3 * 3600e3).toISOString().slice(0, 10); // horário de Brasília
const addMonth = (d: string) => { const x = new Date(d + "T12:00:00Z"); x.setUTCMonth(x.getUTCMonth() + 1); return x.toISOString(); };

async function ownerKiosk(req: Request) {
  const jwt = (req.headers.get("Authorization") ?? "").replace(/^Bearer\s+/i, "");
  if (!jwt) return null;
  const { data: { user } } = await admin.auth.getUser(jwt);
  if (!user) return null;
  const { data } = await admin.from("kiosks").select("*").eq("owner_id", user.id).order("created_at").limit(1);
  return data?.[0] ? { k: data[0], user } : null;
}
async function openInvoice(subId: string) {
  const p = await asaas(`/subscriptions/${subId}/payments?status=PENDING`);
  const pay = p.data?.[0] ?? (await asaas(`/subscriptions/${subId}/payments?status=OVERDUE`)).data?.[0];
  return pay ? { url: pay.invoiceUrl, value: pay.value, due: pay.dueDate, billingType: pay.billingType } : null;
}

async function ensureWebhook(email: string) {
  const url = `${SB_URL}/functions/v1/asaas`;
  const list = await asaas("/webhooks");
  if (list.data?.some((w: any) => w.url === url)) return { ok: true, exists: true };
  await asaas("/webhooks", { method: "POST", body: JSON.stringify({
    name: "Pedivem", url, email, enabled: true, interrupted: false, apiVersion: 3, sendType: "SEQUENTIALLY",
    authToken: await hookToken(),
    events: ["PAYMENT_CONFIRMED", "PAYMENT_RECEIVED", "PAYMENT_OVERDUE", "PAYMENT_REFUNDED", "PAYMENT_CHARGEBACK_REQUESTED", "SUBSCRIPTION_DELETED"],
  }) });
  return { ok: true, created: true };
}

function sameText(a: string, b: string) {
  if (a.length !== b.length) return false;
  let d = 0;
  for (let i = 0; i < a.length; i++) d |= a.charCodeAt(i) ^ b.charCodeAt(i);
  return d === 0;
}

async function handleWebhook(req: Request) {
  if (!sameText(req.headers.get("asaas-access-token") ?? "", await hookToken())) return json({ error: "forbidden" }, 401);
  const ev = await req.json();
  const pay = ev.payment, sub = ev.subscription;
  const kioskId = pay?.externalReference ?? sub?.externalReference;
  if (!kioskId) return json({ ok: true, ignored: true });
  const { data: k } = await admin.from("kiosks").select("id,paid_until,asaas_subscription_id").eq("id", kioskId).maybeSingle();
  if (!k) return json({ ok: true, ignored: true });
  if (pay?.subscription && k.asaas_subscription_id && pay.subscription !== k.asaas_subscription_id) return json({ ok: true, ignored: "old_subscription" });
  const upd: Record<string, unknown> = {};
  switch (ev.event) {
    case "PAYMENT_CONFIRMED":
    case "PAYMENT_RECEIVED": {
      // Nunca confiar só no aviso: confere o pagamento direto no Asaas antes de liberar o plano.
      if (!pay?.id || !k.asaas_subscription_id) return json({ ok: true, ignored: "sem_assinatura" });
      const real = await asaas(`/payments/${pay.id}`).catch(() => null);
      if (!real || real.deleted || real.subscription !== k.asaas_subscription_id || !["CONFIRMED", "RECEIVED", "RECEIVED_IN_CASH"].includes(real.status)) {
        return json({ ok: true, ignored: "pagamento_nao_confirmado" });
      }
      pay.dueDate = real.dueDate; pay.billingType = real.billingType;
      const until = addMonth(pay.dueDate);
      if (!k.paid_until || new Date(until) > new Date(k.paid_until)) upd.paid_until = until;
      upd.plan_status = "active";
      upd.billing_method = pay.billingType === "CREDIT_CARD" ? "card" : "pix";
      break;
    }
    case "PAYMENT_OVERDUE": upd.plan_status = "past_due"; break;
    case "PAYMENT_REFUNDED":
    case "PAYMENT_CHARGEBACK_REQUESTED": upd.plan_status = "past_due"; upd.paid_until = new Date().toISOString(); break;
    case "SUBSCRIPTION_DELETED": upd.plan_status = "canceled"; break;
    default: return json({ ok: true, ignored: ev.event });
  }
  await admin.from("kiosks").update(upd).eq("id", k.id);
  return json({ ok: true });
}

Deno.serve(async (req) => {
  if (req.method === "OPTIONS") return new Response("ok", { headers: CORS });
  if (req.method === "GET") return json({ ok: !!KEY, ambiente: AMBIENTE });
  if (req.method !== "POST") return json({ error: "method" }, 405);
  if (!KEY) return json({ error: "Falta configurar a chave do Asaas." }, 500);
  if (req.headers.get("asaas-access-token") !== null) return handleWebhook(req);

  const body = await req.json().catch(() => ({}));
  const o = await ownerKiosk(req);
  if (!o) return json({ error: "Entre na sua conta de novo." }, 401);
  const { k, user } = o;
  try {
    if (body.action === "setup_webhook") return json(await ensureWebhook(user.email ?? ""));

    if (body.action === "status") {
      if (!k.asaas_subscription_id) return json({ invoice: null });
      return json({ invoice: await openInvoice(k.asaas_subscription_id), method: k.billing_method, ambiente: AMBIENTE });
    }

    if (body.action === "subscribe") {
      const method = body.method === "card" ? "card" : "pix";
      const doc = String(body.cpfCnpj ?? "").replace(/\D/g, "");
      const name = String(body.name ?? "").trim();
      if (!(doc.length === 11 || doc.length === 14)) return json({ error: "CPF ou CNPJ inválido." }, 400);
      if (name.length < 3) return json({ error: "Informe o nome do responsável." }, 400);

      await ensureWebhook(user.email ?? "").catch(() => null);
      let customer = k.asaas_customer_id;
      if (!customer) {
        const c = await asaas("/customers", { method: "POST", body: JSON.stringify({
          name, cpfCnpj: doc, email: user.email, mobilePhone: String(body.phone ?? k.whatsapp ?? "").replace(/\D/g, "") || undefined,
          externalReference: k.id, notificationDisabled: false,
        }) });
        customer = c.id;
      } else {
        await asaas(`/customers/${customer}`, { method: "PUT", body: JSON.stringify({ name, cpfCnpj: doc }) });
      }

      // troca de forma de pagamento: cancela a assinatura anterior
      if (k.asaas_subscription_id) {
        const old = await asaas(`/subscriptions/${k.asaas_subscription_id}`).catch(() => null);
        if (old && !old.deleted && old.billingType === (method === "card" ? "CREDIT_CARD" : "PIX")) {
          const inv = await openInvoice(k.asaas_subscription_id);
          if (inv) return json({ invoice: inv, ambiente: AMBIENTE });
        }
        if (old && !old.deleted) await asaas(`/subscriptions/${k.asaas_subscription_id}`, { method: "DELETE" }).catch(() => null);
      }

      const trialLeft = k.plan_status === "trial" && new Date(k.trial_ends_at) > new Date();
      const due = trialLeft ? new Date(k.trial_ends_at).toISOString().slice(0, 10) : today();
      const s = await asaas("/subscriptions", { method: "POST", body: JSON.stringify({
        customer, billingType: method === "card" ? "CREDIT_CARD" : "PIX", value: PRICE[method],
        nextDueDate: due < today() ? today() : due, cycle: "MONTHLY",
        description: `Pedivem · ${k.name} · plano mensal (${method === "card" ? "cartão" : "Pix"})`,
        externalReference: k.id,
      }) });
      await admin.from("kiosks").update({ asaas_customer_id: customer, asaas_subscription_id: s.id, billing_method: method }).eq("id", k.id);
      return json({ invoice: await openInvoice(s.id), ambiente: AMBIENTE });
    }
    return json({ error: "ação desconhecida" }, 400);
  } catch (e) {
    return json({ error: (e as Error).message }, 400);
  }
});
