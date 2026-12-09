-- Pedivem: schema multi-quiosque
create extension if not exists pgcrypto with schema extensions;

-- ---------- tabelas ----------
create table if not exists public.kiosks (
  id uuid primary key default gen_random_uuid(),
  owner_id uuid not null references auth.users(id) on delete cascade,
  name text not null check (char_length(name) between 2 and 60),
  slug text not null unique check (slug ~ '^[a-z0-9-]{3,40}$'),
  city text,
  whatsapp text,
  plan_status text not null default 'trial' check (plan_status in ('trial','active','past_due','canceled')),
  trial_ends_at timestamptz not null default now() + interval '7 days',
  paid_until timestamptz,
  billing_method text check (billing_method in ('pix','card')),
  asaas_customer_id text,
  asaas_subscription_id text,
  order_seq int not null default 100,
  created_at timestamptz not null default now()
);
create index if not exists kiosks_owner_idx on public.kiosks(owner_id);

create table if not exists public.umbrellas (
  id uuid primary key default gen_random_uuid(),
  kiosk_id uuid not null references public.kiosks(id) on delete cascade,
  code text not null check (char_length(code) between 1 and 6),
  col int not null default 0,
  "row" int not null default 0,
  qr_token text not null unique default substr(replace(gen_random_uuid()::text,'-',''),1,14),
  created_at timestamptz not null default now(),
  unique (kiosk_id, code)
);

create table if not exists public.menu_categories (
  id uuid primary key default gen_random_uuid(),
  kiosk_id uuid not null references public.kiosks(id) on delete cascade,
  name text not null,
  position int not null default 0
);

create table if not exists public.menu_items (
  id uuid primary key default gen_random_uuid(),
  kiosk_id uuid not null references public.kiosks(id) on delete cascade,
  category_id uuid references public.menu_categories(id) on delete set null,
  name text not null,
  description text,
  price numeric(10,2) not null check (price >= 0),
  available boolean not null default true,
  position int not null default 0
);

create table if not exists public.tabs (
  id uuid primary key default gen_random_uuid(),
  kiosk_id uuid not null references public.kiosks(id) on delete cascade,
  umbrella_id uuid not null references public.umbrellas(id) on delete cascade,
  status text not null default 'open' check (status in ('open','closed')),
  opened_at timestamptz not null default now(),
  closed_at timestamptz
);
create unique index if not exists tabs_one_open on public.tabs(umbrella_id) where status = 'open';

create table if not exists public.guests (
  id uuid primary key default gen_random_uuid(),
  kiosk_id uuid not null references public.kiosks(id) on delete cascade,
  tab_id uuid not null references public.tabs(id) on delete cascade,
  name text not null check (char_length(name) between 1 and 20),
  group_no int not null,
  wa_phone text,
  secret text not null default replace(gen_random_uuid()::text,'-',''),
  paid boolean not null default false,
  paid_amount numeric(10,2),
  created_at timestamptz not null default now()
);
create index if not exists guests_tab_idx on public.guests(tab_id);

create table if not exists public.orders (
  id uuid primary key default gen_random_uuid(),
  kiosk_id uuid not null references public.kiosks(id) on delete cascade,
  tab_id uuid not null references public.tabs(id) on delete cascade,
  guest_id uuid references public.guests(id) on delete set null,
  number int not null,
  status text not null default 'new' check (status in ('new','preparing','on_way','delivered','canceled')),
  created_at timestamptz not null default now(),
  updated_at timestamptz not null default now()
);
create index if not exists orders_kiosk_idx on public.orders(kiosk_id, status);

create table if not exists public.order_items (
  id uuid primary key default gen_random_uuid(),
  kiosk_id uuid not null references public.kiosks(id) on delete cascade,
  order_id uuid not null references public.orders(id) on delete cascade,
  guest_id uuid references public.guests(id) on delete set null,
  menu_item_id uuid references public.menu_items(id) on delete set null,
  name text not null,
  unit_price numeric(10,2) not null,
  qty int not null check (qty between 1 and 50)
);
create index if not exists order_items_order_idx on public.order_items(order_id);

create table if not exists public.requests (
  id uuid primary key default gen_random_uuid(),
  kiosk_id uuid not null references public.kiosks(id) on delete cascade,
  tab_id uuid not null references public.tabs(id) on delete cascade,
  guest_id uuid references public.guests(id) on delete set null,
  kind text not null check (kind in ('waiter','bill')),
  guest_ids uuid[],
  status text not null default 'open' check (status in ('open','done')),
  created_at timestamptz not null default now()
);

create table if not exists public.messages (
  id uuid primary key default gen_random_uuid(),
  kiosk_id uuid not null references public.kiosks(id) on delete cascade,
  tab_id uuid not null references public.tabs(id) on delete cascade,
  guest_id uuid references public.guests(id) on delete set null,
  sender text not null check (sender in ('kiosk','guest')),
  body text not null check (char_length(body) between 1 and 500),
  seen boolean not null default false,
  created_at timestamptz not null default now()
);

create table if not exists public.leads (
  id uuid primary key default gen_random_uuid(),
  nome text not null, negocio text not null, cidade text, whatsapp text not null,
  created_at timestamptz not null default now()
);

-- ---------- segurança (RLS) ----------
create or replace function public.pv_is_owner(k uuid) returns boolean
language sql stable security definer set search_path = public as $$
  select exists(select 1 from kiosks where id = k and owner_id = auth.uid())
$$;

alter table public.kiosks enable row level security;
alter table public.umbrellas enable row level security;
alter table public.menu_categories enable row level security;
alter table public.menu_items enable row level security;
alter table public.tabs enable row level security;
alter table public.guests enable row level security;
alter table public.orders enable row level security;
alter table public.order_items enable row level security;
alter table public.requests enable row level security;
alter table public.messages enable row level security;
alter table public.leads enable row level security;

drop policy if exists kiosks_owner_sel on public.kiosks;
create policy kiosks_owner_sel on public.kiosks for select to authenticated using (owner_id = auth.uid());
drop policy if exists kiosks_owner_upd on public.kiosks;
create policy kiosks_owner_upd on public.kiosks for update to authenticated using (owner_id = auth.uid()) with check (owner_id = auth.uid());

do $$
declare t text;
begin
  foreach t in array array['umbrellas','menu_categories','menu_items','tabs','guests','orders','order_items','requests','messages'] loop
    execute format('drop policy if exists %I_owner_all on public.%I', t, t);
    execute format('create policy %I_owner_all on public.%I for all to authenticated using (public.pv_is_owner(kiosk_id)) with check (public.pv_is_owner(kiosk_id))', t, t);
  end loop;
end $$;

drop policy if exists leads_insert on public.leads;
create policy leads_insert on public.leads for insert to anon, authenticated with check (true);

-- campos de cobrança só mudam pelo servidor
revoke update on public.kiosks from authenticated, anon;
grant update (name, slug, city, whatsapp, billing_method) on public.kiosks to authenticated;
revoke insert, delete on public.kiosks from authenticated, anon;

-- ---------- ajudas ----------
create or replace function public.pv_kiosk_active(k public.kiosks) returns boolean
language sql stable as $$
  select k.plan_status = 'active'
      or (k.plan_status = 'trial' and k.trial_ends_at > now())
      or (k.paid_until is not null and k.paid_until + interval '3 days' > now())
$$;

create or replace function public.pv_guest(p_guest uuid, p_secret text) returns public.guests
language plpgsql stable security definer set search_path = public as $$
declare g guests;
begin
  select * into g from guests where id = p_guest and secret = p_secret;
  if g.id is null then raise exception 'sessao_invalida'; end if;
  return g;
end $$;

-- ---------- dono: criar quiosque ----------
create or replace function public.pv_create_kiosk(p_name text, p_slug text, p_city text, p_whatsapp text)
returns public.kiosks language plpgsql security definer set search_path = public as $$
declare k kiosks; c1 uuid; c2 uuid; c3 uuid; i int;
begin
  if auth.uid() is null then raise exception 'login_necessario'; end if;
  insert into kiosks(owner_id, name, slug, city, whatsapp) values (auth.uid(), trim(p_name), lower(p_slug), p_city, p_whatsapp) returning * into k;
  insert into menu_categories(kiosk_id,name,position) values (k.id,'Bebidas',0) returning id into c1;
  insert into menu_categories(kiosk_id,name,position) values (k.id,'Porções',1) returning id into c2;
  insert into menu_categories(kiosk_id,name,position) values (k.id,'Doces',2) returning id into c3;
  insert into menu_items(kiosk_id,category_id,name,description,price,position) values
    (k.id,c1,'Cerveja lata 350 ml','Bem gelada',9,0),(k.id,c1,'Água de coco','Na própria fruta',10,1),(k.id,c1,'Refrigerante lata','Coca, Guaraná ou Fanta',7,2),(k.id,c1,'Água mineral 500 ml','Com ou sem gás',5,3),
    (k.id,c2,'Isca de peixe','Serve 2 a 3 pessoas',68,0),(k.id,c2,'Batata frita','Porção média',38,1),
    (k.id,c3,'Açaí 300 ml','Com banana e granola',22,0);
  for i in 1..6 loop
    insert into umbrellas(kiosk_id, code, col, "row") values (k.id, 'A'||i, i-1, 0);
  end loop;
  return k;
end $$;

-- ---------- cliente ----------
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
        coalesce((select jsonb_agg(jsonb_build_object('id',i.id,'name',i.name,'description',i.description,'price',i.price) order by i.position, i.name)
                  from menu_items i where i.category_id = c.id and i.available),'[]'::jsonb)) order by c.position)
       from menu_categories c where c.kiosk_id = k.id),'[]'::jsonb),
    'groups', coalesce((select jsonb_agg(x) from (
        select jsonb_build_object('group_no',g.group_no,'names',jsonb_agg(g.name order by g.created_at)) x
        from guests g where t.id is not null and g.tab_id = t.id and not g.paid group by g.group_no) s),'[]'::jsonb)
  ) into res;
  return res;
end $$;

create or replace function public.pv_join(p_token text, p_name text, p_groups int[]) returns jsonb
language plpgsql security definer set search_path = public as $$
declare u umbrellas; k kiosks; t tabs; g guests; ng int;
begin
  select * into u from umbrellas where qr_token = p_token;
  if u.id is null then raise exception 'qr_invalido'; end if;
  select * into k from kiosks where id = u.kiosk_id;
  if not pv_kiosk_active(k) then raise exception 'quiosque_inativo'; end if;
  select * into t from tabs where umbrella_id = u.id and status = 'open' for update;
  if t.id is null then
    insert into tabs(kiosk_id, umbrella_id) values (k.id, u.id) returning * into t;
  end if;
  select coalesce(max(group_no),0)+1 into ng from guests where tab_id = t.id;
  insert into guests(kiosk_id, tab_id, name, group_no) values (k.id, t.id, left(trim(p_name),20), ng) returning * into g;
  if p_groups is not null and array_length(p_groups,1) > 0 then
    update guests set group_no = ng where tab_id = t.id and not paid and group_no = any(p_groups);
  end if;
  return jsonb_build_object('guest_id', g.id, 'secret', g.secret);
end $$;

create or replace function public.pv_state(p_guest uuid, p_secret text) returns jsonb
language plpgsql stable security definer set search_path = public as $$
declare g guests; u umbrellas; t tabs; res jsonb;
begin
  g := pv_guest(p_guest, p_secret);
  select * into t from tabs where id = g.tab_id;
  select * into u from umbrellas where id = t.umbrella_id;
  select jsonb_build_object(
    'me', jsonb_build_object('id',g.id,'name',g.name,'group_no',g.group_no,'paid',g.paid,'paid_amount',g.paid_amount,'wa',g.wa_phone is not null),
    'umbrella', u.code,
    'tab_open', t.status = 'open',
    'people', coalesce((select jsonb_agg(jsonb_build_object('id',x.id,'name',x.name,'group_no',x.group_no,
        'total', coalesce((select sum(oi.unit_price*oi.qty) from order_items oi join orders o on o.id=oi.order_id where oi.guest_id = x.id and o.status <> 'canceled'),0),
        'items', case when x.group_no = g.group_no then coalesce((select jsonb_agg(jsonb_build_object('name',oi.name,'qty',oi.qty,'price',oi.unit_price))
                  from order_items oi join orders o on o.id=oi.order_id where oi.guest_id = x.id and o.status <> 'canceled'),'[]'::jsonb) else '[]'::jsonb end)
        order by x.created_at) from guests x where x.tab_id = t.id and not x.paid),'[]'::jsonb),
    'orders', coalesce((select jsonb_agg(jsonb_build_object('id',o.id,'number',o.number,'status',o.status,'created_at',o.created_at,'by',gg.name,
        'items',(select jsonb_agg(jsonb_build_object('name',oi.name,'qty',oi.qty)) from order_items oi where oi.order_id=o.id)) order by o.created_at)
       from orders o join guests gg on gg.id = o.guest_id where o.tab_id = t.id and gg.group_no = g.group_no and not gg.paid and o.status in ('new','preparing','on_way')),'[]'::jsonb),
    'bill_open', exists(select 1 from requests r where r.tab_id = t.id and r.kind='bill' and r.status='open' and g.id = any(r.guest_ids)),
    'waiter_open', exists(select 1 from requests r where r.tab_id = t.id and r.kind='waiter' and r.status='open'),
    'messages', coalesce((select jsonb_agg(jsonb_build_object('sender',m.sender,'body',m.body,'created_at',m.created_at) order by m.created_at)
       from messages m where m.tab_id = t.id and (m.guest_id = g.id or (m.sender='kiosk' and m.guest_id is null))),'[]'::jsonb)
  ) into res;
  return res;
end $$;

create or replace function public.pv_regroup(p_guest uuid, p_secret text, p_groups int[]) returns void
language plpgsql security definer set search_path = public as $$
declare g guests; ng int;
begin
  g := pv_guest(p_guest, p_secret);
  select coalesce(max(group_no),0)+1 into ng from guests where tab_id = g.tab_id;
  update guests set group_no = ng where id = g.id;
  if p_groups is not null and array_length(p_groups,1) > 0 then
    update guests set group_no = ng where tab_id = g.tab_id and not paid and id <> g.id and group_no = any(p_groups);
  end if;
end $$;

create or replace function public.pv_order(p_guest uuid, p_secret text, p_items jsonb) returns int
language plpgsql security definer set search_path = public as $$
declare g guests; k kiosks; o orders; it jsonb; mi menu_items; n int; q int; cnt int := 0;
begin
  g := pv_guest(p_guest, p_secret);
  if g.paid then raise exception 'conta_fechada'; end if;
  update kiosks set order_seq = order_seq + 1 where id = g.kiosk_id returning * into k;
  if not pv_kiosk_active(k) then raise exception 'quiosque_inativo'; end if;
  insert into orders(kiosk_id, tab_id, guest_id, number) values (k.id, g.tab_id, g.id, k.order_seq) returning * into o;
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

create or replace function public.pv_call(p_guest uuid, p_secret text) returns void
language plpgsql security definer set search_path = public as $$
declare g guests;
begin
  g := pv_guest(p_guest, p_secret);
  if not exists(select 1 from requests where tab_id = g.tab_id and kind='waiter' and status='open') then
    insert into requests(kiosk_id, tab_id, guest_id, kind) values (g.kiosk_id, g.tab_id, g.id, 'waiter');
  end if;
end $$;

create or replace function public.pv_bill(p_guest uuid, p_secret text, p_all boolean) returns void
language plpgsql security definer set search_path = public as $$
declare g guests; ids uuid[];
begin
  g := pv_guest(p_guest, p_secret);
  if p_all then select array_agg(id) into ids from guests where tab_id = g.tab_id and not paid;
  else select array_agg(id) into ids from guests where tab_id = g.tab_id and not paid and group_no = g.group_no; end if;
  insert into requests(kiosk_id, tab_id, guest_id, kind, guest_ids) values (g.kiosk_id, g.tab_id, g.id, 'bill', ids);
end $$;

create or replace function public.pv_message(p_guest uuid, p_secret text, p_body text) returns void
language plpgsql security definer set search_path = public as $$
declare g guests;
begin
  g := pv_guest(p_guest, p_secret);
  insert into messages(kiosk_id, tab_id, guest_id, sender, body) values (g.kiosk_id, g.tab_id, g.id, 'guest', left(p_body,500));
end $$;

create or replace function public.pv_set_wa(p_guest uuid, p_secret text, p_phone text) returns void
language plpgsql security definer set search_path = public as $$
declare g guests;
begin
  g := pv_guest(p_guest, p_secret);
  update guests set wa_phone = nullif(regexp_replace(coalesce(p_phone,''),'\D','','g'),'') where id = g.id;
end $$;

-- ---------- dono: fechar conta ----------
create or replace function public.pv_close_guests(p_tab uuid, p_guests uuid[]) returns numeric
language plpgsql security definer set search_path = public as $$
declare t tabs; total numeric := 0; gid uuid; v numeric;
begin
  select * into t from tabs where id = p_tab;
  if t.id is null or not pv_is_owner(t.kiosk_id) then raise exception 'sem_permissao'; end if;
  foreach gid in array p_guests loop
    select coalesce(sum(oi.unit_price*oi.qty),0) into v from order_items oi join orders o on o.id=oi.order_id where oi.guest_id = gid and o.status <> 'canceled';
    update guests set paid = true, paid_amount = v where id = gid and tab_id = p_tab and not paid;
    total := total + v;
  end loop;
  update orders set status='delivered', updated_at=now() where tab_id = p_tab and guest_id = any(p_guests) and status in ('new','preparing','on_way');
  update requests set status='done' where tab_id = p_tab and kind='bill' and status='open' and guest_ids && p_guests;
  if not exists(select 1 from guests where tab_id = p_tab and not paid) then
    update tabs set status='closed', closed_at=now() where id = p_tab;
    update requests set status='done' where tab_id = p_tab and status='open';
  end if;
  return total;
end $$;

-- ---------- permissões das funções ----------
revoke all on function public.pv_guest(uuid,text) from public, anon, authenticated;
grant execute on function public.pv_menu(text) to anon, authenticated;
grant execute on function public.pv_join(text,text,int[]) to anon, authenticated;
grant execute on function public.pv_state(uuid,text) to anon, authenticated;
grant execute on function public.pv_regroup(uuid,text,int[]) to anon, authenticated;
grant execute on function public.pv_order(uuid,text,jsonb) to anon, authenticated;
grant execute on function public.pv_call(uuid,text) to anon, authenticated;
grant execute on function public.pv_bill(uuid,text,boolean) to anon, authenticated;
grant execute on function public.pv_message(uuid,text,text) to anon, authenticated;
grant execute on function public.pv_set_wa(uuid,text,text) to anon, authenticated;
revoke all on function public.pv_create_kiosk(text,text,text,text) from public, anon;
grant execute on function public.pv_create_kiosk(text,text,text,text) to authenticated;
revoke all on function public.pv_close_guests(uuid,uuid[]) from public, anon;
grant execute on function public.pv_close_guests(uuid,uuid[]) to authenticated;

-- ---------- tempo real para o painel ----------
do $$
declare t text;
begin
  foreach t in array array['orders','order_items','requests','messages','guests','tabs'] loop
    begin
      execute format('alter publication supabase_realtime add table public.%I', t);
    exception when duplicate_object then null;
    end;
  end loop;
end $$;
