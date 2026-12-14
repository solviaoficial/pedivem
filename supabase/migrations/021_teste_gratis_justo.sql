-- Teste grátis justo para quem volta com o mesmo e-mail
-- Antes: qualquer e-mail que já teve conta apagada voltava com o teste ZERADO (até quando o próprio
-- administrador apagou a conta). Agora:
--   * conta apagada pelo administrador  -> volta com 7 dias completos
--   * conta apagada pelo próprio dono   -> volta com os dias que ainda tinha (0 se já tinha usado)
-- e o painel sabe explicar o porquê (kiosks.trial_reused + pv_trial_preview).
begin;

alter table public.kiosks add column if not exists trial_reused boolean not null default false;

create or replace function public.pv_kiosk_returning() returns trigger
language plpgsql security definer set search_path = public as $$
declare d deleted_accounts;
begin
  if coalesce(new.created_by_admin, false) then return new; end if;
  select da.* into d from deleted_accounts da join auth.users u on pv_email_hash(u.email) = da.email_hash
   where u.id = new.owner_id limit 1;
  if d.email_hash is null then return new; end if;
  new.trial_reused := true;
  if coalesce(d.by_admin, false) then
    new.trial_ends_at := now() + interval '7 days';
  else
    new.trial_ends_at := now() + make_interval(days => greatest(0, least(coalesce(d.trial_days_left, 0), 7)));
  end if;
  return new;
end $$;

-- Antes de criar o quiosque, o painel pergunta quantos dias de teste a pessoa vai ter
create or replace function public.pv_trial_preview() returns jsonb
language plpgsql stable security definer set search_path = public as $$
declare d deleted_accounts; em text;
begin
  if auth.uid() is null then return null; end if;
  select email into em from auth.users where id = auth.uid();
  select * into d from deleted_accounts where email_hash = pv_email_hash(em) limit 1;
  if d.email_hash is null then return jsonb_build_object('returning', false, 'days', 7); end if;
  return jsonb_build_object('returning', true, 'days',
    case when coalesce(d.by_admin, false) then 7 else greatest(0, least(coalesce(d.trial_days_left, 0), 7)) end);
end $$;
revoke all on function public.pv_trial_preview() from public, anon;
grant execute on function public.pv_trial_preview() to authenticated;

-- Corrige quem já foi prejudicado pela regra antiga (conta apagada pelo administrador e teste zerado)
update public.kiosks k set trial_ends_at = k.created_at + interval '7 days', trial_reused = true
 where k.plan_status = 'trial' and not coalesce(k.created_by_admin, false)
   and k.trial_ends_at <= k.created_at + interval '1 minute'
   and exists (select 1 from deleted_accounts da join auth.users u on pv_email_hash(u.email) = da.email_hash
               where u.id = k.owner_id and coalesce(da.by_admin, false));

commit;
