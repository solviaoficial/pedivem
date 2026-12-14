-- 017 · Mensalidade pelo Mercado Pago (Pix avulso todo mês ou assinatura no cartão)
alter table public.kiosks add column if not exists mp_preapproval_id text;   -- assinatura no cartão
alter table public.kiosks add column if not exists mp_pix_payment_id text;   -- último Pix gerado (reaproveitado enquanto válido)

-- registro de cada pagamento confirmado: impede liberar o mesmo pagamento duas vezes
create table if not exists public.billing_payments (
  provider text not null default 'mercadopago',
  payment_id text not null,
  kiosk_id uuid references public.kiosks(id) on delete set null,
  amount numeric not null,
  method text,
  status text not null,
  paid_until timestamptz,
  created_at timestamptz not null default now(),
  primary key (provider, payment_id)
);
alter table public.billing_payments enable row level security;
revoke all on public.billing_payments from anon, authenticated;
grant all on public.billing_payments to service_role;
drop policy if exists billing_payments_owner_sel on public.billing_payments;
create policy billing_payments_owner_sel on public.billing_payments for select to authenticated using (public.pv_is_owner(kiosk_id));
grant select on public.billing_payments to authenticated;

-- libera 1 mês de plano para um pagamento confirmado (só o servidor chama; não repete o mesmo pagamento)
create or replace function public.pv_apply_payment(p_payment text, p_kiosk uuid, p_amount numeric, p_method text) returns timestamptz
language plpgsql security definer set search_path = public as $$
declare k kiosks; base timestamptz; novo timestamptz;
begin
  select * into k from kiosks where id = p_kiosk for update;
  if k.id is null then raise exception 'quiosque_inexistente'; end if;
  if exists (select 1 from billing_payments where provider = 'mercadopago' and payment_id = p_payment) then
    return k.paid_until;   -- já aplicado
  end if;
  base := greatest(now(), coalesce(k.paid_until, now()), case when k.plan_status = 'trial' then k.trial_ends_at else now() end);
  novo := base + interval '1 month';
  update kiosks set plan_status = 'active', paid_until = novo, billing_method = p_method where id = k.id;
  insert into billing_payments(provider, payment_id, kiosk_id, amount, method, status, paid_until)
    values ('mercadopago', p_payment, k.id, p_amount, p_method, 'approved', novo);
  return novo;
end $$;
revoke all on function public.pv_apply_payment(text, uuid, numeric, text) from public, anon, authenticated;
grant execute on function public.pv_apply_payment(text, uuid, numeric, text) to service_role;
