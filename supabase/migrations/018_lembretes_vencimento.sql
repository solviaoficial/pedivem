-- 018 · Lembrete por e-mail quando faltam 5, 3 e 1 dia para vencer a mensalidade (Pix)
-- Um envio por quiosque, por vencimento e por aviso (5, 3, 1). Se um dia o envio falhar,
-- o próximo envio manda o aviso que ainda falta (ex.: perdeu o de 5 dias com 4 dias restantes).

create table if not exists public.billing_reminders (
  kiosk_id uuid not null references public.kiosks(id) on delete cascade,
  paid_until timestamptz not null,
  days int not null check (days in (5, 3, 1)),
  sent_at timestamptz not null default now(),
  primary key (kiosk_id, paid_until, days)
);
alter table public.billing_reminders enable row level security;
revoke all on public.billing_reminders from anon, authenticated;

-- chave interna que só o agendador e a função conhecem (ninguém de fora lê esta tabela)
create table if not exists public.app_internal (key text primary key, value text not null);
alter table public.app_internal enable row level security;
revoke all on public.app_internal from anon, authenticated;
insert into public.app_internal(key, value)
  values ('cron_key', replace(gen_random_uuid()::text, '-', '') || replace(gen_random_uuid()::text, '-', ''))
  on conflict (key) do nothing;

-- quiosques que precisam do aviso agora (datas no horário de Brasília)
create or replace function public.pv_due_reminders()
returns table (kiosk_id uuid, kiosk_name text, owner_id uuid, paid_until timestamptz, days_left int, threshold int)
language sql stable security definer set search_path = public as $$
  with base as (
    select k.id, k.name, k.owner_id, k.paid_until,
           ((k.paid_until at time zone 'America/Sao_Paulo')::date - (now() at time zone 'America/Sao_Paulo')::date) as d
    from kiosks k
    where k.plan_status = 'active'
      and k.paid_until is not null
      and k.paid_until > now()
      and not (coalesce(k.billing_method, 'pix') = 'card' and k.mp_preapproval_id is not null)  -- cartão renova sozinho
  ), alvo as (
    select b.*, case when b.d <= 1 then 1 when b.d <= 3 then 3 when b.d <= 5 then 5 end as t
    from base b where b.d between 1 and 5
  )
  select a.id, a.name, a.owner_id, a.paid_until, a.d, a.t
  from alvo a
  where not exists (select 1 from billing_reminders r where r.kiosk_id = a.id and r.paid_until = a.paid_until and r.days = a.t);
$$;
revoke all on function public.pv_due_reminders() from public, anon, authenticated;
grant execute on function public.pv_due_reminders() to service_role;

-- agendador: todo dia às 9h (Brasília = 12h UTC) chama a função de lembretes
create extension if not exists pg_net;
create extension if not exists pg_cron;
select cron.unschedule(jobid) from cron.job where jobname = 'pedivem-lembretes';
select cron.schedule('pedivem-lembretes', '0 12 * * *', $cron$
  select net.http_post(
    url := 'https://kxffsjrgtgqhcscjfkmq.supabase.co/functions/v1/lembretes',
    headers := jsonb_build_object('Content-Type', 'application/json', 'x-cron-key', (select value from public.app_internal where key = 'cron_key')),
    body := '{}'::jsonb,
    timeout_milliseconds := 30000
  );
$cron$);
