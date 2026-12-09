-- Pedivem 004 · registro de uso da IA do cardápio (limite diário por quiosque)
create table if not exists public.ai_usage (
  id bigint generated always as identity primary key,
  kiosk_id uuid not null references public.kiosks(id) on delete cascade,
  kind text not null,
  provider text,
  items int,
  created_at timestamptz not null default now()
);
create index if not exists ai_usage_kiosk_idx on public.ai_usage(kiosk_id, created_at);
alter table public.ai_usage enable row level security;
drop policy if exists ai_usage_owner_sel on public.ai_usage;
create policy ai_usage_owner_sel on public.ai_usage for select to authenticated using (public.pv_is_owner(kiosk_id));
select 'ok' as resultado;
