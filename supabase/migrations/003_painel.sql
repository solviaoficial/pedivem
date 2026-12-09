-- Pedivem 003 · equipe (garçom/cozinha), fotos no cardápio, histórico e relatórios

-- ---------- colunas novas ----------
alter table public.guests add column if not exists paid_at timestamptz;
update public.guests set paid_at = created_at where paid and paid_at is null;
alter table public.menu_items add column if not exists photo_url text;
create index if not exists guests_paid_idx on public.guests(kiosk_id, paid_at) where paid;
create index if not exists orders_created_idx on public.orders(kiosk_id, created_at);

-- ---------- equipe ----------
create table if not exists public.kiosk_staff (
  id uuid primary key default gen_random_uuid(),
  kiosk_id uuid not null references public.kiosks(id) on delete cascade,
  email text not null check (position('@' in email) > 1),
  name text not null check (char_length(name) between 1 and 40),
  role text not null default 'garcom' check (role in ('garcom','cozinha')),
  user_id uuid references auth.users(id) on delete set null,
  created_at timestamptz not null default now(),
  unique (kiosk_id, email)
);
alter table public.kiosk_staff enable row level security;

create or replace function public.pv_is_member(k uuid) returns boolean
language sql stable security definer set search_path = public as $$
  select exists(select 1 from kiosks where id = k and owner_id = auth.uid())
      or exists(select 1 from kiosk_staff where kiosk_id = k and user_id = auth.uid())
$$;

create or replace function public.pv_accept_invites() returns int
language plpgsql security definer set search_path = public as $$
declare n int;
begin
  if auth.uid() is null then return 0; end if;
  update kiosk_staff set user_id = auth.uid()
   where user_id is null and lower(email) = lower(coalesce(auth.jwt()->>'email',''));
  get diagnostics n = row_count;
  return n;
end $$;
revoke all on function public.pv_accept_invites() from public, anon;
grant execute on function public.pv_accept_invites() to authenticated;

drop policy if exists staff_owner_all on public.kiosk_staff;
create policy staff_owner_all on public.kiosk_staff for all to authenticated using (public.pv_is_owner(kiosk_id)) with check (public.pv_is_owner(kiosk_id));
drop policy if exists staff_self_sel on public.kiosk_staff;
create policy staff_self_sel on public.kiosk_staff for select to authenticated using (user_id = auth.uid());

-- quiosque: a equipe também enxerga
drop policy if exists kiosks_member_sel on public.kiosks;
create policy kiosks_member_sel on public.kiosks for select to authenticated using (public.pv_is_member(id));

-- operação (pedidos, contas, chamados, mensagens): dono e equipe
do $$
declare t text;
begin
  foreach t in array array['tabs','guests','orders','order_items','requests','messages'] loop
    execute format('drop policy if exists %I_owner_all on public.%I', t, t);
    execute format('drop policy if exists %I_member_all on public.%I', t, t);
    execute format('create policy %I_member_all on public.%I for all to authenticated using (public.pv_is_member(kiosk_id)) with check (public.pv_is_member(kiosk_id))', t, t);
  end loop;
  -- mapa e cardápio: equipe só lê, dono edita
  foreach t in array array['umbrellas','menu_categories','menu_items'] loop
    execute format('drop policy if exists %I_member_sel on public.%I', t, t);
    execute format('create policy %I_member_sel on public.%I for select to authenticated using (public.pv_is_member(kiosk_id))', t, t);
  end loop;
end $$;

-- ---------- fechar conta: dono ou equipe, grava a hora ----------
create or replace function public.pv_close_guests(p_tab uuid, p_guests uuid[]) returns numeric
language plpgsql security definer set search_path = public as $$
declare t tabs; total numeric := 0; gid uuid; v numeric;
begin
  select * into t from tabs where id = p_tab;
  if t.id is null or not pv_is_member(t.kiosk_id) then raise exception 'sem_permissao'; end if;
  foreach gid in array p_guests loop
    select coalesce(sum(oi.unit_price*oi.qty),0) into v from order_items oi join orders o on o.id=oi.order_id where oi.guest_id = gid and o.status <> 'canceled';
    update guests set paid = true, paid_amount = v, paid_at = now() where id = gid and tab_id = p_tab and not paid;
    if found then total := total + v; end if;
  end loop;
  update orders set status='delivered', updated_at=now() where tab_id = p_tab and guest_id = any(p_guests) and status in ('new','preparing','on_way');
  update requests set status='done' where tab_id = p_tab and kind='bill' and status='open' and guest_ids && p_guests;
  if not exists(select 1 from guests where tab_id = p_tab and not paid) then
    update tabs set status='closed', closed_at=now() where id = p_tab;
    update requests set status='done' where tab_id = p_tab and status='open';
  end if;
  return total;
end $$;

-- ---------- cardápio do cliente com foto ----------
create or replace function public.pv_menu(p_token text) returns jsonb
language plpgsql stable security definer set search_path = public as $$
declare u umbrellas; k kiosks; t tabs; res jsonb;
begin
  select * into u from umbrellas where qr_token = p_token;
  if u.id is null then raise exception 'qr_invalido'; end if;
  select * into k from kiosks where id = u.kiosk_id;
  select * into t from tabs where umbrella_id = u.id and status = 'open';
  select jsonb_build_object(
    'kiosk', jsonb_build_object('name',k.name,'slug',k.slug,'active',pv_kiosk_active(k)),
    'umbrella', u.code,
    'categories', coalesce((select jsonb_agg(jsonb_build_object('id',c.id,'name',c.name,'items',
        coalesce((select jsonb_agg(jsonb_build_object('id',i.id,'name',i.name,'description',i.description,'price',i.price,'photo',i.photo_url) order by i.position, i.name)
                  from menu_items i where i.category_id = c.id and i.available),'[]'::jsonb)) order by c.position)
       from menu_categories c where c.kiosk_id = k.id),'[]'::jsonb),
    'groups', coalesce((select jsonb_agg(x) from (
        select jsonb_build_object('group_no',g.group_no,'names',jsonb_agg(g.name order by g.created_at)) x
        from guests g where t.id is not null and g.tab_id = t.id and not g.paid group by g.group_no) s),'[]'::jsonb)
  ) into res;
  return res;
end $$;

-- ---------- relatório (dono) ----------
create or replace function public.pv_report(p_kiosk uuid, p_from date, p_to date) returns jsonb
language plpgsql stable security definer set search_path = public as $$
declare res jsonb; tz text := 'America/Sao_Paulo';
begin
  if not pv_is_owner(p_kiosk) then raise exception 'sem_permissao'; end if;
  select jsonb_build_object(
    'days', coalesce((select jsonb_agg(jsonb_build_object('day',d::date,'revenue',coalesce(r.rev,0),'orders',coalesce(o.n,0),'people',coalesce(r.ppl,0)) order by d)
       from generate_series(p_from, p_to, interval '1 day') d
       left join (select (paid_at at time zone tz)::date as dia, sum(paid_amount) rev, count(*) ppl from guests
                  where kiosk_id = p_kiosk and paid and paid_at >= (p_from::timestamp at time zone tz) and paid_at < ((p_to+1)::timestamp at time zone tz) group by 1) r on r.dia = d::date
       left join (select (created_at at time zone tz)::date as dia, count(*) n from orders
                  where kiosk_id = p_kiosk and status <> 'canceled' and created_at >= (p_from::timestamp at time zone tz) and created_at < ((p_to+1)::timestamp at time zone tz) group by 1) o on o.dia = d::date),'[]'::jsonb),
    'items', coalesce((select jsonb_agg(x order by (x->>'revenue')::numeric desc) from (
       select jsonb_build_object('name',oi.name,'qty',sum(oi.qty),'revenue',sum(oi.qty*oi.unit_price)) x
         from order_items oi join orders o on o.id = oi.order_id
        where o.kiosk_id = p_kiosk and o.status <> 'canceled' and o.created_at >= (p_from::timestamp at time zone tz) and o.created_at < ((p_to+1)::timestamp at time zone tz)
        group by oi.name order by sum(oi.qty*oi.unit_price) desc limit 15) s),'[]'::jsonb)
  ) into res;
  return res;
end $$;
revoke all on function public.pv_report(uuid,date,date) from public, anon;
grant execute on function public.pv_report(uuid,date,date) to authenticated;

-- ---------- fotos do cardápio (Storage) ----------
insert into storage.buckets (id, name, public, file_size_limit, allowed_mime_types)
values ('menu','menu',true, 2097152, array['image/jpeg','image/webp','image/png'])
on conflict (id) do update set public = true;

drop policy if exists menu_photos_ins on storage.objects;
create policy menu_photos_ins on storage.objects for insert to authenticated
  with check (bucket_id = 'menu' and exists(select 1 from public.kiosks k where k.id::text = (storage.foldername(objects.name))[1] and k.owner_id = auth.uid()));
drop policy if exists menu_photos_upd on storage.objects;
create policy menu_photos_upd on storage.objects for update to authenticated
  using (bucket_id = 'menu' and exists(select 1 from public.kiosks k where k.id::text = (storage.foldername(objects.name))[1] and k.owner_id = auth.uid()));
drop policy if exists menu_photos_del on storage.objects;
create policy menu_photos_del on storage.objects for delete to authenticated
  using (bucket_id = 'menu' and exists(select 1 from public.kiosks k where k.id::text = (storage.foldername(objects.name))[1] and k.owner_id = auth.uid()));

select 'ok' as resultado;
