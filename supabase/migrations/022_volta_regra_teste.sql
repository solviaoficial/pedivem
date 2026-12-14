-- Volta a regra contra abuso do teste grátis (pedido do Kevyn):
-- e-mail que já teve conta apagada volta SEM teste grátis, como era antes da 021.
-- Fica da 021: a marca kiosks.trial_reused e o aviso antes de criar o quiosque (pv_trial_preview).
begin;

create or replace function public.pv_kiosk_returning() returns trigger
language plpgsql security definer set search_path = public as $$
begin
  if not coalesce(new.created_by_admin, false) and exists (
    select 1 from deleted_accounts d join auth.users u on pv_email_hash(u.email) = d.email_hash
     where u.id = new.owner_id) then
    new.trial_ends_at := now();
    new.trial_reused := true;
  end if;
  return new;
end $$;

create or replace function public.pv_trial_preview() returns jsonb
language plpgsql stable security definer set search_path = public as $$
declare em text;
begin
  if auth.uid() is null then return null; end if;
  select email into em from auth.users where id = auth.uid();
  if exists (select 1 from deleted_accounts where email_hash = pv_email_hash(em)) then
    return jsonb_build_object('returning', true, 'days', 0);
  end if;
  return jsonb_build_object('returning', false, 'days', 7);
end $$;
revoke all on function public.pv_trial_preview() from public, anon;
grant execute on function public.pv_trial_preview() to authenticated;

-- desfaz a correção que a 021 fez nos quiosques de quem voltou
update public.kiosks set trial_ends_at = created_at
 where trial_reused and plan_status = 'trial' and not coalesce(created_by_admin, false)
   and trial_ends_at = created_at + interval '7 days';

commit;
