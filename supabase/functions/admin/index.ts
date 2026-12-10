// Pedivem · ações do administrador da plataforma (só quem está em platform_admins, com e-mail confirmado)
// POST JSON com Authorization: Bearer <jwt do admin>
//   {action:"create", email, owner_name, kiosk_name, city, whatsapp, trial_days, umbrellas, note, send_email}
//   {action:"link", kiosk_id}     -> link de acesso de uso único (para mostrar em QR ou mandar no WhatsApp)
//   {action:"resend", kiosk_id}   -> reenvia o convite por e-mail (precisa de SMTP próprio para e-mails fora da equipe)
import { createClient } from "npm:@supabase/supabase-js@2.45.4";

const SB_URL = Deno.env.get("SUPABASE_URL")!;
const ANON = Deno.env.get("SUPABASE_ANON_KEY") ?? "";
const SITE = Deno.env.get("PEDIVEM_APP_URL") ?? "https://solviaoficial.github.io/pedivem/app/";
function serviceKey() {
  try { const j = JSON.parse(Deno.env.get("SUPABASE_SECRET_KEYS") ?? "{}"); const v = j.default ?? Object.values(j)[0]; if (v) return String(v); } catch { /* chave antiga */ }
  return Deno.env.get("SUPABASE_SERVICE_ROLE_KEY")!;
}
const svc = createClient(SB_URL, serviceKey(), { auth: { persistSession: false, autoRefreshToken: false } });

const CORS = {
  "Access-Control-Allow-Origin": "*",
  "Access-Control-Allow-Headers": "authorization, x-client-info, apikey, content-type",
  "Access-Control-Allow-Methods": "POST, OPTIONS",
};
const json = (b: unknown, s = 200) => new Response(JSON.stringify(b), { status: s, headers: { ...CORS, "Content-Type": "application/json" } });
const clean = (v: unknown, max = 120) => String(v ?? "").trim().slice(0, max);

async function requireAdmin(req: Request) {
  const jwt = (req.headers.get("Authorization") ?? "").replace(/^Bearer\s+/i, "");
  if (!jwt) throw new Error("login_necessario");
  const { data: { user }, error } = await svc.auth.getUser(jwt);
  if (error || !user) throw new Error("login_necessario");
  if (!user.email_confirmed_at) throw new Error("sem_permissao");
  const { data } = await svc.from("platform_admins").select("email").ilike("email", user.email ?? "").maybeSingle();
  if (!data) throw new Error("sem_permissao");
  return user;
}

async function userByEmail(email: string) {
  for (let page = 1; page <= 20; page++) {
    const { data, error } = await svc.auth.admin.listUsers({ page, perPage: 200 });
    if (error) throw error;
    const u = data.users.find((x) => (x.email ?? "").toLowerCase() === email);
    if (u) return u;
    if (data.users.length < 200) return null;
  }
  return null;
}

async function accessLink(user: { email?: string; email_confirmed_at?: string | null }) {
  const type = user.email_confirmed_at ? "recovery" : "invite";
  const { data, error } = await svc.auth.admin.generateLink({ type, email: user.email!, options: { redirectTo: SITE } } as any);
  if (error) throw error;
  return { link: data.properties?.action_link, type };
}

async function sendInvite(email: string, name: string) {
  const { error } = await svc.auth.admin.inviteUserByEmail(email, { redirectTo: SITE, data: { name } });
  return error ? (/not authorized|rate limit/i.test(error.message) ? error.message : error.message) : null;
}

Deno.serve(async (req) => {
  if (req.method === "OPTIONS") return new Response("ok", { headers: CORS });
  try {
    await requireAdmin(req);
    const b = await req.json().catch(() => ({}));

    if (b.action === "create") {
      const email = clean(b.email, 160).toLowerCase();
      if (!/^[^@\s]+@[^@\s]+\.[^@\s]+$/.test(email)) throw new Error("email_invalido");
      const kname = clean(b.kiosk_name, 60);
      if (kname.length < 2) throw new Error("nome_invalido");
      let user = await userByEmail(email);
      let emailError: string | null = null, emailSent = false, link: string | undefined;
      if (!user) {
        if (b.send_email) {
          emailError = await sendInvite(email, clean(b.owner_name));
          emailSent = !emailError;
          user = await userByEmail(email);
        }
        if (!user) {
          // e-mail não saiu (ou não foi pedido): cria o acesso por link de uso único
          const r = await svc.auth.admin.generateLink({ type: "invite", email, options: { redirectTo: SITE, data: { name: clean(b.owner_name) } } } as any);
          if (r.error) throw r.error;
          link = r.data.properties?.action_link;
          user = r.data.user as any;
        }
      }
      const { data: own } = await svc.from("kiosks").select("id,name").eq("owner_id", user!.id).maybeSingle();
      if (own) throw new Error("ja_tem_quiosque:" + own.name);
      const { data: k, error } = await svc.rpc("pv_seed_kiosk", {
        p_owner: user!.id, p_name: kname, p_city: clean(b.city, 60), p_whatsapp: clean(b.whatsapp, 30),
        p_owner_name: clean(b.owner_name, 80), p_trial_days: Number(b.trial_days) || 7, p_note: clean(b.note, 500),
        p_umbrellas: Number(b.umbrellas) || 10,
      });
      if (error) throw error;
      if (!emailSent && !link) link = (await accessLink(user!)).link;
      return json({ ok: true, kiosk: k, email_sent: emailSent, email_error: emailError, link, confirmed: !!user!.email_confirmed_at });
    }

    if (b.action === "link" || b.action === "resend") {
      const { data: k } = await svc.from("kiosks").select("owner_id,owner_name").eq("id", b.kiosk_id).maybeSingle();
      if (!k) throw new Error("nao_encontrado");
      const { data: { user }, error } = await svc.auth.admin.getUserById(k.owner_id);
      if (error || !user) throw new Error("nao_encontrado");
      if (b.action === "link") return json({ ok: true, ...(await accessLink(user)), confirmed: !!user.email_confirmed_at, email: user.email });
      let err: string | null;
      if (user.email_confirmed_at) {
        const r = await svc.auth.resetPasswordForEmail(user.email!, { redirectTo: SITE });
        err = r.error?.message ?? null;
      } else err = await sendInvite(user.email!, k.owner_name ?? "");
      return json({ ok: !err, email_error: err });
    }

    return json({ error: "acao_invalida" }, 400);
  } catch (e) {
    const m = (e as Error)?.message ?? String(e);
    return json({ error: m }, /login_necessario|sem_permissao/.test(m) ? 403 : 400);
  }
});
