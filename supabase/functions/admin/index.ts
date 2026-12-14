// Pedivem · ações do administrador da plataforma (só quem está em platform_admins, com e-mail confirmado)
// POST JSON com Authorization: Bearer <jwt do admin>
//   {action:"create", email, owner_name, kiosk_name, city, whatsapp, trial_days, umbrellas, note, send_email}
//   {action:"link", kiosk_id}     -> link de acesso de uso único (para mostrar em QR ou mandar no WhatsApp)
//   {action:"resend", kiosk_id}   -> reenvia o convite por e-mail
//   {action:"delete", kiosk_id, confirm}            -> admin exclui o cliente (cancela assinatura e apaga tudo)
//   {action:"delete_self", password, confirm:"EXCLUIR"} -> o próprio dono exclui a conta dele
//   {action:"invite_staff", staff_id, mode:"email"|"link"}  -> proprietário ou administrador local convida a equipe
import { createClient } from "npm:@supabase/supabase-js@2.45.4";

const SB_URL = Deno.env.get("SUPABASE_URL")!;
const ANON = Deno.env.get("SUPABASE_ANON_KEY") ?? "";
const SITE = Deno.env.get("PEDIVEM_APP_URL") ?? "https://pedivem.solviaoficial.com/app/";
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

async function requireUser(req: Request) {
  const jwt = (req.headers.get("Authorization") ?? "").replace(/^Bearer\s+/i, "");
  if (!jwt) throw new Error("login_necessario");
  const { data: { user }, error } = await svc.auth.getUser(jwt);
  if (error || !user) throw new Error("login_necessario");
  return user;
}

async function requireAdmin(req: Request) {
  const user = await requireUser(req);
  if (!user.email_confirmed_at) throw new Error("sem_permissao");
  const { data } = await svc.from("platform_admins").select("email").ilike("email", (user.email ?? "").replace(/[\\%_]/g, (c) => "\\" + c)).maybeSingle();
  if (!data) throw new Error("sem_permissao");
  return user;
}

async function linkedUser(id: string) {
  const { data, error } = await svc.auth.admin.getUserById(id);
  if (error) throw error;
  return data.user;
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

async function sendInvite(email: string, name: string, extra: Record<string, unknown> = {}) {
  const { error } = await svc.auth.admin.inviteUserByEmail(email, { redirectTo: SITE, data: { name, ...extra } });
  return error ? (/not authorized|rate limit/i.test(error.message) ? error.message : error.message) : null;
}

const ASAAS_KEY = Deno.env.get("ASAAS_API_KEY") ?? "";
const ASAAS_BASE = Deno.env.get("ASAAS_BASE") ?? (ASAAS_KEY.startsWith("$aact_prod_") ? "https://api.asaas.com/v3" : "https://api-sandbox.asaas.com/v3");

// apaga o quiosque inteiro: cancela a assinatura, remove fotos, dados e o login do dono
async function wipeKiosk(kioskId: string, byAdmin: boolean) {
  const { data: info, error } = await svc.rpc("pv_delete_record", { p_kiosk: kioskId, p_by_admin: byAdmin });
  if (error) throw error;
  let billing = "sem_assinatura";
  // Mercado Pago: cancela a assinatura no cartão, se houver
  const MP_TOKEN = Deno.env.get("MP_ACCESS_TOKEN") ?? "";
  const { data: mpk } = await svc.from("kiosks").select("mp_preapproval_id").eq("id", kioskId).maybeSingle();
  if (mpk?.mp_preapproval_id && MP_TOKEN) {
    const r = await fetch(`https://api.mercadopago.com/preapproval/${mpk.mp_preapproval_id}`, { method: "PUT", headers: { Authorization: `Bearer ${MP_TOKEN}`, "Content-Type": "application/json" }, body: JSON.stringify({ status: "cancelled" }) });
    billing = r.ok || r.status === 404 ? "assinatura_cancelada" : "falha_ao_cancelar";
  }
  if (info.subscription_id && ASAAS_KEY) {
    const r = await fetch(`${ASAAS_BASE}/subscriptions/${info.subscription_id}`, { method: "DELETE", headers: { access_token: ASAAS_KEY } });
    billing = r.ok || r.status === 404 ? "assinatura_cancelada" : "falha_ao_cancelar";
  }
  try {
    const st = svc.storage.from("menu");
    const { data: files } = await st.list(kioskId, { limit: 1000 });
    if (files?.length) await st.remove(files.map((f) => `${kioskId}/${f.name}`));
  } catch { /* sem fotos */ }
  const del = await svc.from("kiosks").delete().eq("id", kioskId);
  if (del.error) throw del.error;
  // o login do dono só é apagado se ele não for administrador e não tiver outro quiosque
  if (!info.owner_is_admin) {
    const { count } = await svc.from("kiosks").select("id", { count: "exact", head: true }).eq("owner_id", info.owner_id);
    if (!count) await svc.auth.admin.deleteUser(info.owner_id);
  }
  return { billing, name: info.name };
}

Deno.serve(async (req) => {
  if (req.method === "OPTIONS") return new Response("ok", { headers: CORS });
  try {
    const b = await req.json().catch(() => ({}));

    if (b.action === "delete_self") {
      const user = await requireUser(req);
      if (String(b.confirm ?? "").trim().toUpperCase() !== "EXCLUIR") throw new Error("confirmacao_invalida");
      // confere a senha de novo antes de apagar
      const check = createClient(SB_URL, ANON || Deno.env.get("SUPABASE_PUBLISHABLE_KEY") || serviceKey(), { auth: { persistSession: false, autoRefreshToken: false } });
      const { error: pe } = await check.auth.signInWithPassword({ email: user.email!, password: String(b.password ?? "") });
      if (pe) throw new Error("senha_incorreta");
      const { data: k } = await svc.from("kiosks").select("id").eq("owner_id", user.id).maybeSingle();
      if (!k) throw new Error("nao_encontrado");
      const r = await wipeKiosk(k.id, false);
      return json({ ok: true, ...r });
    }

    if (b.action === "invite_staff") {
      const user = await requireUser(req);
      const { data: st } = await svc.from("kiosk_staff").select("id,email,name,role,user_id,kiosk_id").eq("id", b.staff_id).maybeSingle();
      if (!st) throw new Error("nao_encontrado");
      const { data: kk } = await svc.from("kiosks").select("owner_id,name").eq("id", st.kiosk_id).maybeSingle();
      if (!kk) throw new Error("sem_permissao");
      if (kk.owner_id !== user.id) {
        const { data: manager } = await svc.from("kiosk_staff").select("id")
          .eq("kiosk_id", st.kiosk_id).eq("user_id", user.id).eq("role", "admin").limit(1).maybeSingle();
        if (!manager) throw new Error("sem_permissao");
      }
      const deliveryFailure = (limited: boolean, existing: boolean) => json({
        ok: false, existing, email_sent: false, email_error: limited ? "limite" : "envio",
        error: limited ? "Limite de e-mails atingido. Tente novamente em alguns minutos." : "O e-mail não foi enviado. Verifique o endereço e tente novamente.",
      });
      const email = String(st.email).trim().toLowerCase();
      const meta = { kiosk: kk.name, role: st.role === "admin" ? "administrador" : st.role === "cozinha" ? "cozinha" : "garçom" };
      const u = st.user_id
        ? await linkedUser(st.user_id)
        : await userByEmail(email);
      // Não mandar uma recuperação para o e-mail antigo de uma conta vinculada.
      if (st.user_id && (!u || u.id !== st.user_id || u.email?.toLowerCase() !== email)) {
        throw new Error("conta_divergente");
      }
      if (u?.email_confirmed_at || st.user_id) {
        if (!u?.email_confirmed_at || !u.email) throw new Error("conta_divergente");
        if (!st.user_id) {
          const { data: linked, error } = await svc.from("kiosk_staff").update({ user_id: u.id })
            .eq("id", st.id).eq("kiosk_id", st.kiosk_id).eq("email", st.email).is("user_id", null)
            .select("id").maybeSingle();
          if (error) throw error;
          if (!linked) throw new Error("equipe_alterada");
        }
        // Nunca expor links de recuperação de contas existentes ao gestor.
        if (b.mode === "link") return json({ ok: true, existing: true, email, email_sent: false });
        const { error } = await svc.auth.resetPasswordForEmail(u.email, { redirectTo: SITE });
        if (error) return deliveryFailure(error.status === 429 || /rate limit|after \d+ seconds/i.test(error.message), true);
        return json({ ok: true, existing: true, email, email_sent: true });
      }
      if (b.mode !== "link") {
        const err = await sendInvite(email, st.name, meta);
        if (!err) return json({ ok: true, email_sent: true, email });
        if (/rate limit|after \d+ seconds/i.test(err)) return deliveryFailure(true, false);
        if (!/not authorized|smtp|sending/i.test(err)) throw new Error(err);
        return deliveryFailure(false, false);
      }
      const r = await svc.auth.admin.generateLink({ type: "invite", email, options: { redirectTo: SITE, data: { name: st.name, ...meta } } } as any);
      if (r.error) throw r.error;
      return json({ ok: true, link: r.data.properties?.action_link, email, email_sent: false });
    }

    await requireAdmin(req);

    if (b.action === "delete") {
      const { data: k } = await svc.from("kiosks").select("id,name").eq("id", b.kiosk_id).maybeSingle();
      if (!k) throw new Error("nao_encontrado");
      if (String(b.confirm ?? "").trim().toLowerCase() !== String(k.name).trim().toLowerCase()) throw new Error("confirmacao_invalida");
      const r = await wipeKiosk(k.id, true);
      return json({ ok: true, ...r });
    }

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
    return json({ error: m }, /login_necessario|sem_permissao|senha_incorreta/.test(m) ? 403 : 400);
  }
});
