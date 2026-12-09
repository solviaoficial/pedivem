-- assinatura: só vale enquanto o pagamento estiver em dia (+3 dias de tolerância)
create or replace function public.pv_kiosk_active(k public.kiosks) returns boolean
language sql stable as $$
  select (k.plan_status = 'trial' and k.trial_ends_at > now())
      or (k.plan_status in ('active','past_due') and k.paid_until is not null and k.paid_until + interval '3 days' > now())
$$;
-- forma de pagamento só muda pelo servidor
revoke update on public.kiosks from authenticated, anon;
grant update (name, slug, city, whatsapp) on public.kiosks to authenticated;
