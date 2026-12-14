-- 014 · Chat interno da equipe (quiosque, garçons e cozinha)
create table if not exists public.staff_chat (
  id uuid primary key default gen_random_uuid(),
  kiosk_id uuid not null references public.kiosks(id) on delete cascade,
  user_id uuid references auth.users(id) on delete set null,
  name text not null default 'Equipe',
  role text not null default 'garcom' check (role in ('owner','admin','garcom','cozinha')),
  body text not null check (char_length(btrim(body)) between 1 and 500),
  created_at timestamptz not null default now()
);
create index if not exists staff_chat_kiosk_time on public.staff_chat (kiosk_id, created_at desc);
alter table public.staff_chat enable row level security;
alter table public.staff_chat drop constraint if exists staff_chat_role_check;
alter table public.staff_chat add constraint staff_chat_role_check check (role in ('owner','admin','garcom','cozinha'));

-- quem envia, o nome e a função vêm do servidor (ninguém se passa por outra pessoa)
create or replace function public.pv_staff_chat_before() returns trigger
language plpgsql security definer set search_path = public as $$
declare k kiosks; st kiosk_staff; n int;
begin
  if auth.uid() is null then raise exception 'sem_permissao'; end if;
  select * into k from kiosks where id = new.kiosk_id;
  if k.id is null then raise exception 'sem_permissao'; end if;
  new.user_id := auth.uid();
  new.body := btrim(new.body);
  new.created_at := now();
  if k.owner_id = auth.uid() then
    new.role := 'owner';
    new.name := coalesce(nullif(btrim(split_part(k.owner_name,' ',1)),''), 'Quiosque');
  else
    select * into st from kiosk_staff where kiosk_id = k.id and user_id = auth.uid();
    if st.id is null then raise exception 'sem_permissao'; end if;
    new.role := st.role;
    new.name := left(st.name, 40);
  end if;
  select count(*) into n from staff_chat where kiosk_id = k.id and user_id = auth.uid() and created_at > now() - interval '1 minute';
  if n >= 20 then raise exception 'muitas_mensagens'; end if;
  -- guarda só os últimos 7 dias
  delete from staff_chat where kiosk_id = k.id and created_at < now() - interval '7 days';
  return new;
end $$;
drop trigger if exists staff_chat_before on public.staff_chat;
create trigger staff_chat_before before insert on public.staff_chat for each row execute function public.pv_staff_chat_before();

drop policy if exists staff_chat_sel on public.staff_chat;
create policy staff_chat_sel on public.staff_chat for select to authenticated using (public.pv_is_member(kiosk_id));
drop policy if exists staff_chat_ins on public.staff_chat;
create policy staff_chat_ins on public.staff_chat for insert to authenticated with check (public.pv_is_member(kiosk_id));

grant select, insert on public.staff_chat to authenticated;
grant all on public.staff_chat to service_role;

do $$ begin
  if not exists (select 1 from pg_publication_tables where pubname='supabase_realtime' and schemaname='public' and tablename='staff_chat') then
    alter publication supabase_realtime add table public.staff_chat;
  end if;
end $$;
