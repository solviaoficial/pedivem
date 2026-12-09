-- 008 · confiabilidade: pedido idempotente, limites anti-abuso, pedido recusado, keepalive

-- 1) pedido idempotente: o celular manda um client_ref; se a internet cair e ele reenviar, não duplica
alter table public.orders add column if not exists client_ref text;
create unique index if not exists orders_guest_ref on public.orders(guest_id, client_ref) where client_ref is not null;
create index if not exists orders_guest_created on public.orders(guest_id, created_at);

drop function if exists public.pv_order(uuid,text,jsonb);
drop function if exists public.pv_order(uuid,text,jsonb,text);
create function public.pv_order(p_guest uuid, p_secret text, p_items jsonb, p_ref text default null) returns int
language plpgsql security definer set search_path = public as $$
declare g guests; k kiosks; o orders; it jsonb; mi menu_items; q int; cnt int := 0; prev int;
begin
  g := pv_guest(p_guest, p_secret);
  if g.paid then raise exception 'conta_fechada'; end if;
  if p_ref is not null then
    p_ref := left(p_ref, 64);
    select number into prev from orders where guest_id = g.id and client_ref = p_ref;
    if prev is not null then return prev; end if;
  end if;
  if jsonb_typeof(p_items) <> 'array' or jsonb_array_length(p_items) = 0 then raise exception 'pedido_vazio'; end if;
  if jsonb_array_length(p_items) > 40 then raise exception 'pedido_grande'; end if;
  if (select count(*) from orders where guest_id = g.id and created_at > now() - interval '1 minute') >= 6 then
    raise exception 'muitos_pedidos';
  end if;
  update kiosks set order_seq = order_seq + 1 where id = g.kiosk_id returning * into k;
  if not pv_kiosk_active(k) then raise exception 'quiosque_inativo'; end if;
  begin
    insert into orders(kiosk_id, tab_id, guest_id, number, client_ref) values (k.id, g.tab_id, g.id, k.order_seq, p_ref) returning * into o;
  exception when unique_violation then
    select number into prev from orders where guest_id = g.id and client_ref = p_ref;
    return prev;
  end;
  for it in select * from jsonb_array_elements(p_items) loop
    select * into mi from menu_items where id = (it->>'id')::uuid and kiosk_id = k.id and available;
    q := least(greatest(coalesce((it->>'qty')::int,0),0),50);
    if mi.id is not null and q > 0 then
      insert into order_items(kiosk_id, order_id, guest_id, menu_item_id, name, unit_price, qty) values (k.id, o.id, g.id, mi.id, mi.name, mi.price, q);
      cnt := cnt + 1;
    end if;
  end loop;
  if cnt = 0 then raise exception 'pedido_vazio'; end if;
  return o.number;
end $$;
grant execute on function public.pv_order(uuid,text,jsonb,text) to anon, authenticated;

-- 2) limites anti-abuso (QR fotografado, trote, robô)
create or replace function public.pv_guard_guest() returns trigger
language plpgsql security definer set search_path = public as $$
begin
  if (select count(*) from guests where tab_id = new.tab_id and not paid) >= 30 then raise exception 'guarda_sol_cheio'; end if;
  if (select count(*) from guests where tab_id = new.tab_id and created_at > now() - interval '1 minute') >= 8 then raise exception 'muitas_entradas'; end if;
  return new;
end $$;
drop trigger if exists pv_guard_guest on public.guests;
create trigger pv_guard_guest before insert on public.guests for each row execute function public.pv_guard_guest();

create or replace function public.pv_guard_msg() returns trigger
language plpgsql security definer set search_path = public as $$
begin
  if new.sender = 'guest' and (select count(*) from messages where guest_id = new.guest_id and created_at > now() - interval '1 minute') >= 5 then
    raise exception 'muitas_mensagens';
  end if;
  return new;
end $$;
drop trigger if exists pv_guard_msg on public.messages;
create trigger pv_guard_msg before insert on public.messages for each row execute function public.pv_guard_msg();

-- 3) o cliente fica sabendo quando um pedido é recusado (e não vê "entregue" por engano)
do $$ begin
  if exists (select 1 from pg_proc p join pg_namespace n on n.oid=p.pronamespace where n.nspname='public' and p.proname='pv_state')
     and not exists (select 1 from pg_proc p join pg_namespace n on n.oid=p.pronamespace where n.nspname='public' and p.proname='pv_state_base') then
    alter function public.pv_state(uuid,text) rename to pv_state_base;
  end if;
end $$;
revoke execute on function public.pv_state_base(uuid,text) from anon, authenticated, public;

create or replace function public.pv_state(p_guest uuid, p_secret text) returns jsonb
language plpgsql security definer set search_path = public as $$
declare r jsonb; g guests;
begin
  r := pv_state_base(p_guest, p_secret);
  select * into g from guests where id = p_guest;
  return r || jsonb_build_object(
    'canceled', coalesce((select jsonb_agg(o.number order by o.number) from orders o join guests gg on gg.id = o.guest_id
                          where o.tab_id = g.tab_id and gg.group_no = g.group_no and o.status = 'canceled'
                            and o.updated_at > now() - interval '30 minutes'), '[]'::jsonb),
    'server_time', now());
end $$;
grant execute on function public.pv_state(uuid,text) to anon, authenticated;

-- 4) keepalive: chamado 1x por dia pelo GitHub Actions para o projeto nunca "dormir"
create table if not exists public.heartbeat (id int primary key default 1, at timestamptz not null default now(), check (id = 1));
alter table public.heartbeat enable row level security;
create or replace function public.pv_ping() returns timestamptz
language sql security definer set search_path = public as $$
  insert into heartbeat(id, at) values (1, now()) on conflict (id) do update set at = excluded.at returning at;
$$;
grant execute on function public.pv_ping() to anon, authenticated;

-- 5) "fantasmas": quem escaneou, digitou o nome e foi embora sem pedir nada
--    some da pergunta "você está com alguém?" após 20 min e, se só sobrarem fantasmas, o guarda-sol é liberado
create or replace function public.pv_menu(p_token text) returns jsonb
language plpgsql security definer set search_path = public as $$
declare u umbrellas; k kiosks; t tabs; res jsonb;
begin
  select * into u from umbrellas where qr_token = p_token;
  if u.id is null then raise exception 'qr_invalido'; end if;
  select * into k from kiosks where id = u.kiosk_id;
  select * into t from tabs where umbrella_id = u.id and status = 'open';
  if t.id is not null and not exists (
       select 1 from guests g where g.tab_id = t.id and not g.paid
         and (g.created_at > now() - interval '45 minutes'
              or exists (select 1 from orders o where o.guest_id = g.id and o.status <> 'canceled')
              or exists (select 1 from requests r where r.guest_id = g.id and r.status = 'open')))
  then
    update guests set paid = true, paid_amount = 0, paid_at = now(), pending_group = null where tab_id = t.id and not paid;
    update requests set status = 'done' where tab_id = t.id and status = 'open';
    update tabs set status = 'closed', closed_at = now() where id = t.id;
    t := null;
  end if;
  select jsonb_build_object(
    'kiosk', jsonb_build_object('name',k.name,'slug',k.slug,'active',pv_kiosk_active(k)),
    'umbrella', u.code,
    'categories', coalesce((select jsonb_agg(jsonb_build_object('id',c.id,'name',c.name,'items',
        coalesce((select jsonb_agg(jsonb_build_object('id',i.id,'name',i.name,'description',i.description,'price',i.price,'photo',i.photo_url) order by i.position, i.name)
                  from menu_items i where i.category_id = c.id and i.available),'[]'::jsonb)) order by c.position)
       from menu_categories c where c.kiosk_id = k.id),'[]'::jsonb),
    'groups', coalesce((select jsonb_agg(x) from (
        select jsonb_build_object('group_no',g.group_no,'names',jsonb_agg(g.name order by g.created_at)) x
        from guests g where t.id is not null and g.tab_id = t.id and not g.paid
          and (g.created_at > now() - interval '20 minutes' or exists (select 1 from orders o where o.guest_id = g.id and o.status <> 'canceled'))
        group by g.group_no) s),'[]'::jsonb)
  ) into res;
  return res;
end $$;
grant execute on function public.pv_menu(text) to anon, authenticated;
