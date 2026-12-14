// Pedivem · lembrete de vencimento da mensalidade (faltando 5, 3 e 1 dia)
// Chamado todo dia às 9h (Brasília) pelo agendador do banco (pg_cron), com o cabeçalho x-cron-key.
//   POST {}                -> envia os lembretes que estão para sair
//   POST {"dry":true}      -> só lista quem receberia (não envia nada)
//   POST {"teste":"email"} -> manda um e-mail de exemplo para esse endereço
// Envio pelo Resend (mesma conta do e-mail de login): segredo RESEND_API_KEY.
import { createClient } from "npm:@supabase/supabase-js@2.45.4";

const SB_URL = Deno.env.get("SUPABASE_URL")!;
function serviceKey() {
  try { const j = JSON.parse(Deno.env.get("SUPABASE_SECRET_KEYS") ?? "{}"); const v = j.default ?? Object.values(j)[0]; if (v) return String(v); } catch { /* chave antiga */ }
  return Deno.env.get("SUPABASE_SERVICE_ROLE_KEY")!;
}
const admin = createClient(SB_URL, serviceKey(), { auth: { persistSession: false } });
const RESEND = Deno.env.get("RESEND_API_KEY") ?? "";
const FROM = Deno.env.get("REMINDER_FROM") ?? "Pedivem <pedivem-no-reply@solviaoficial.com>";
const SITE = "https://pedivem.solviaoficial.com/app/#assinatura";
const json = (b: unknown, s = 200) => new Response(JSON.stringify(b), { status: s, headers: { "Content-Type": "application/json" } });

function same(a: string, b: string) {
  if (!a || a.length !== b.length) return false;
  let d = 0; for (let i = 0; i < a.length; i++) d |= a.charCodeAt(i) ^ b.charCodeAt(i);
  return d === 0;
}
const esc = (s: string) => s.replace(/[&<>"']/g, (c) => ({ "&": "&amp;", "<": "&lt;", ">": "&gt;", '"': "&quot;", "'": "&#39;" }[c]!));

function emailHtml(kiosk: string, days: number, due: Date) {
  const data = due.toLocaleDateString("pt-BR", { timeZone: "America/Sao_Paulo", weekday: "long", day: "2-digit", month: "long" });
  const grace = new Date(due.getTime() + 3 * 864e5).toLocaleDateString("pt-BR", { timeZone: "America/Sao_Paulo", day: "2-digit", month: "2-digit" });
  const quando = days === 1 ? "amanhã" : `em ${days} dias`;
  const cor = days === 1 ? "#c2410c" : "#06262e";
  return `<!doctype html><html lang="pt-BR"><body style="margin:0;background:#f4efe6;font-family:Arial,Helvetica,sans-serif;color:#06262e">
<table role="presentation" width="100%" cellpadding="0" cellspacing="0" style="background:#f4efe6;padding:24px 12px"><tr><td align="center">
<table role="presentation" width="100%" cellpadding="0" cellspacing="0" style="max-width:520px;background:#ffffff;border-radius:20px;overflow:hidden">
<tr><td style="background:#06262e;padding:22px 26px;color:#ffffff;font-size:20px;font-weight:bold">☂ pedivem</td></tr>
<tr><td style="padding:28px 26px 8px">
<p style="margin:0 0 6px;font-size:14px;color:#5b6b6e">${esc(kiosk)}</p>
<h1 style="margin:0 0 14px;font-size:24px;line-height:1.25;color:${cor}">Sua assinatura vence ${quando}</h1>
<p style="margin:0 0 18px;font-size:16px;line-height:1.5">O plano do Pedivem está pago até <b>${esc(data)}</b>. Para os pedidos pelo QR Code continuarem funcionando, pague a mensalidade de <b>R$ 95</b> pelo Pix no painel.</p>
<table role="presentation" cellpadding="0" cellspacing="0"><tr><td style="background:#ff6b35;border-radius:14px">
<a href="${SITE}" style="display:inline-block;padding:14px 22px;color:#ffffff;font-size:16px;font-weight:bold;text-decoration:none">Pagar com Pix</a></td></tr></table>
<p style="margin:18px 0 0;font-size:14px;line-height:1.5;color:#5b6b6e">Pagando antes, você não perde nenhum dia: o novo mês começa a contar a partir do vencimento atual. Se passar da data, o sistema ainda funciona até ${grace}.</p>
</td></tr>
<tr><td style="padding:22px 26px 26px;font-size:12px;color:#8a9799">Você recebe este aviso porque é o responsável pelo quiosque no Pedivem. Se já pagou, pode ignorar este e-mail.</td></tr>
</table></td></tr></table></body></html>`;
}

async function sendMail(to: string, subject: string, html: string) {
  const r = await fetch("https://api.resend.com/emails", {
    method: "POST",
    headers: { Authorization: `Bearer ${RESEND}`, "Content-Type": "application/json" },
    body: JSON.stringify({ from: FROM, to: [to], subject, html }),
  });
  if (!r.ok) throw new Error(`resend ${r.status}: ${(await r.text()).slice(0, 300)}`);
}

Deno.serve(async (req) => {
  if (req.method !== "POST") return json({ ok: true, envio: !!RESEND });
  const { data: k } = await admin.from("app_internal").select("value").eq("key", "cron_key").maybeSingle();
  if (!k?.value || !same(req.headers.get("x-cron-key") ?? "", k.value)) return json({ error: "forbidden" }, 401);
  const body = await req.json().catch(() => ({}));
  // e-mail de teste: {"teste":"voce@exemplo.com"} manda um exemplo (3 dias) para esse endereço
  if (typeof body.teste === "string" && /^[^@\s]+@[^@\s]+\.[^@\s]+$/.test(body.teste)) {
    if (!RESEND) return json({ error: "Falta o segredo RESEND_API_KEY." }, 500);
    try { await sendMail(body.teste, "[Teste] Sua assinatura do Pedivem vence em 3 dias", emailHtml("Quiosque de teste", 3, new Date(Date.now() + 3 * 864e5))); return json({ ok: true, teste: body.teste }); }
    catch (e) { console.error("lembretes_teste", (e as Error).message); return json({ error: (e as Error).message }, 502); }
  }
  const { data: due, error } = await admin.rpc("pv_due_reminders");
  if (error) { console.error("lembretes_rpc", error.message); return json({ error: error.message }, 500); }
  const out: unknown[] = [];
  for (const d of due ?? []) {
    const { data: u } = await admin.auth.admin.getUserById(d.owner_id);
    const to = u?.user?.email;
    if (!to) { out.push({ kiosk: d.kiosk_id, skip: "sem_email" }); continue; }
    if (body.dry) { out.push({ kiosk: d.kiosk_name, dias: d.days_left, aviso: d.threshold }); continue; }
    if (!RESEND) return json({ error: "Falta o segredo RESEND_API_KEY." }, 500);
    // reserva antes de enviar: se o agendador rodar duas vezes, só um envia
    const { data: got } = await admin.from("billing_reminders").insert({ kiosk_id: d.kiosk_id, paid_until: d.paid_until, days: d.threshold }).select("kiosk_id");
    if (!got?.length) continue;
    try {
      const days = Number(d.days_left);
      await sendMail(to, days === 1 ? "Sua assinatura do Pedivem vence amanhã" : `Sua assinatura do Pedivem vence em ${days} dias`, emailHtml(d.kiosk_name, days, new Date(d.paid_until)));
      out.push({ kiosk: d.kiosk_name, aviso: d.threshold, enviado: true });
    } catch (e) {
      // libera para tentar de novo no próximo envio
      await admin.from("billing_reminders").delete().eq("kiosk_id", d.kiosk_id).eq("paid_until", d.paid_until).eq("days", d.threshold);
      console.error("lembretes_envio", d.kiosk_id, (e as Error).message);
      out.push({ kiosk: d.kiosk_name, erro: (e as Error).message });
    }
  }
  return json({ ok: true, total: out.length, itens: out });
});
