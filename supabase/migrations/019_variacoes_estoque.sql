-- 019 · Variações de produto (ex.: Suco → Morango, Abacaxi) e estoque opcional de ingredientes
-- • Cada produto pode ter variações, cada uma com preço próprio (vazio = preço do produto).
-- • Estoque é opcional por quiosque (kiosks.stock_enabled). Ligado: cada pedido desconta os ingredientes
--   da receita; quando um ingrediente não dá para a receita, a variação (ou o produto) sai do cardápio.
-- • Pedido cancelado devolve o que foi descontado. Repor/zerar: dono, administrador e cozinha.

-- ---------- estrutura ----------
alter table public.kiosks add column if not exists stock_enabled boolean not null default false;
grant update (stock_enabled) on public.kiosks to authenticated;   -- a política de update já exige dono/admin

create table if not exists public.menu_variants (
  id uuid primary key default gen_random_uuid(),
  kiosk_id uuid not null references public.kiosks(id) on delete cascade,
  item_id uuid not null references public.menu_items(id) on delete cascade,
  name text not null check (char_length(btrim(name)) between 1 and 60),
  price numeric(10,2) check (price is null or price >= 0),
  available boolean not null default true,
  position int not null default 0,
  created_at timestamptz not null default now()
);
create index if not exists menu_variants_item_idx on public.menu_variants(item_id, position);

create table if not exists public.ingredients (
  id uuid primary key default gen_random_uuid(),
  kiosk_id uuid not null references public.kiosks(id) on delete cascade,
  name text not null check (char_length(btrim(name)) between 1 and 60),
  unit text not null default 'un' check (unit in ('un','g','kg','ml','l')),
  qty numeric(12,3) not null default 0 check (qty >= 0),
  low_alert numeric(12,3) check (low_alert is null or low_alert >= 0),
  position int not null default 0,
  created_at timestamptz not null default now()
);
create index if not exists ingredients_kiosk_idx on public.ingredients(kiosk_id, position, name);

-- receita: quanto de cada ingrediente sai por unidade vendida.
-- variant_id vazio = vale para o produto todo (ex.: o copo vale para todos os sabores).
create table if not exists public.menu_recipes (
  id uuid primary key default gen_random_uuid(),
  kiosk_id uuid not null references public.kiosks(id) on delete cascade,
  item_id uuid not null references public.menu_items(id) on delete cascade,
  variant_id uuid references public.menu_variants(id) on delete cascade,
  ingredient_id uuid not null references public.ingredients(id) on delete cascade,
  qty numeric(12,3) not null check (qty > 0 and qty <= 100000)
);
create unique index if not exists menu_recipes_uniq on public.menu_recipes(item_id, coalesce(variant_id,'00000000-0000-0000-0000-000000000000'::uuid), ingredient_id);
create index if not exists menu_recipes_ing_idx on public.menu_recipes(ingredient_id);

create table if not exists public.stock_moves (
  id bigserial primary key,
  kiosk_id uuid not null references public.kiosks(id) on delete cascade,
  ingredient_id uuid not null references public.ingredients(id) on delete cascade,
  delta numeric(12,3) not null,
  reason text not null check (reason in ('pedido','cancelado','reposicao','ajuste','zerado','inicial')),
  order_id uuid references public.orders(id) on delete set null,
  by_name text,
  created_at timestamptz not null default now()
);
create index if not exists stock_moves_kiosk_idx on public.stock_moves(kiosk_id, created_at desc);
create index if not exists stock_moves_order_idx on public.stock_moves(order_id) where order_id is not null;

alter table public.order_items add column if not exists variant_id uuid references public.menu_variants(id) on delete set null;
alter table public.order_items add column if not exists variant_name text;

-- ---------- segurança ----------
alter table public.menu_variants enable row level security;
alter table public.ingredients enable row level security;
alter table public.menu_recipes enable row level security;
alter table public.stock_moves enable row level security;

create or replace function public.pv_can_stock(k uuid) returns boolean
language sql stable security definer set search_path = public as $$
  select public.pv_can_manage(k) or exists (
    select 1 from public.kiosk_staff s where s.kiosk_id = k and s.user_id = auth.uid() and s.role = 'cozinha')
$$;
revoke all on function public.pv_can_stock(uuid) from public, anon;
grant execute on function public.pv_can_stock(uuid) to authenticated;

drop policy if exists menu_variants_member_sel on public.menu_variants;
drop policy if exists menu_variants_manage_all on public.menu_variants;
create policy menu_variants_member_sel on public.menu_variants for select to authenticated using (pv_is_member(kiosk_id));
create policy menu_variants_manage_all on public.menu_variants for all to authenticated using (pv_can_manage(kiosk_id)) with check (pv_can_manage(kiosk_id));

drop policy if exists menu_recipes_member_sel on public.menu_recipes;
drop policy if exists menu_recipes_manage_all on public.menu_recipes;
create policy menu_recipes_member_sel on public.menu_recipes for select to authenticated using (pv_is_member(kiosk_id));
create policy menu_recipes_manage_all on public.menu_recipes for all to authenticated using (pv_can_manage(kiosk_id)) with check (pv_can_manage(kiosk_id));

drop policy if exists ingredients_member_sel on public.ingredients;
drop policy if exists ingredients_manage_all on public.ingredients;
create policy ingredients_member_sel on public.ingredients for select to authenticated using (pv_is_member(kiosk_id));
create policy ingredients_manage_all on public.ingredients for all to authenticated using (pv_can_manage(kiosk_id)) with check (pv_can_manage(kiosk_id));

drop policy if exists stock_moves_sel on public.stock_moves;
create policy stock_moves_sel on public.stock_moves for select to authenticated using (pv_can_stock(kiosk_id));

revoke all on public.menu_variants, public.menu_recipes, public.ingredients, public.stock_moves from anon;
grant select, insert, update, delete on public.menu_variants, public.menu_recipes to authenticated;
grant select, insert, delete on public.ingredients to authenticated;
grant select on public.stock_moves to authenticated;
revoke insert, update, delete on public.stock_moves from authenticated;
-- quantidade só muda pelo pv_stock_set (fica registrado quem mexeu); o cadastro cria com a quantidade inicial
revoke update on public.ingredients from authenticated;
grant update (name, unit, low_alert, position) on public.ingredients to authenticated;
revoke usage, select on sequence public.stock_moves_id_seq from anon, authenticated;

-- tudo do mesmo quiosque (ninguém pendura variação/receita no produto de outro quiosque)
create or replace function public.pv_menu_same_kiosk() returns trigger
language plpgsql security definer set search_path = public as $$
begin
  if not exists (select 1 from menu_items where id = new.item_id and kiosk_id = new.kiosk_id) then raise exception 'item_invalido'; end if;
  if tg_table_name = 'menu_recipes' then
    if new.variant_id is not null and not exists (select 1 from menu_variants where id = new.variant_id and item_id = new.item_id) then raise exception 'variacao_invalida'; end if;
    if not exists (select 1 from ingredients where id = new.ingredient_id and kiosk_id = new.kiosk_id) then raise exception 'ingrediente_invalido'; end if;
  end if;
  return new;
end $$;
drop trigger if exists pv_variants_same_kiosk on public.menu_variants;
create trigger pv_variants_same_kiosk before insert or update on public.menu_variants for each row execute function public.pv_menu_same_kiosk();
drop trigger if exists pv_recipes_same_kiosk on public.menu_recipes;
create trigger pv_recipes_same_kiosk before insert or update on public.menu_recipes for each row execute function public.pv_menu_same_kiosk();

-- limites de tamanho (cadastro abusivo)
create or replace function public.pv_menu_limits() returns trigger
language plpgsql security definer set search_path = public as $$
begin
  if tg_table_name = 'menu_variants' then
    if (select count(*) from menu_variants where item_id = new.item_id) >= 30 then raise exception 'muitas_variacoes'; end if;
  elsif tg_table_name = 'ingredients' then
    if (select count(*) from ingredients where kiosk_id = new.kiosk_id) >= 300 then raise exception 'muitos_ingredientes'; end if;
  elsif tg_table_name = 'menu_recipes' then
    if (select count(*) from menu_recipes where item_id = new.item_id) >= 200 then raise exception 'receita_grande'; end if;
  end if;
  return new;
end $$;
drop trigger if exists pv_variants_limit on public.menu_variants;
create trigger pv_variants_limit before insert on public.menu_variants for each row execute function public.pv_menu_limits();
drop trigger if exists pv_ingredients_limit on public.ingredients;
create trigger pv_ingredients_limit before insert on public.ingredients for each row execute function public.pv_menu_limits();
drop trigger if exists pv_recipes_limit on public.menu_recipes;
create trigger pv_recipes_limit before insert on public.menu_recipes for each row execute function public.pv_menu_limits();

-- quantidade inicial fica no histórico
create or replace function public.pv_ingredient_created() returns trigger
language plpgsql security definer set search_path = public as $$
begin
  if new.qty > 0 then
    insert into stock_moves(kiosk_id, ingredient_id, delta, reason, by_name) values (new.kiosk_id, new.id, new.qty, 'inicial', pv_staff_name(new.kiosk_id));
  end if;
  return new;
end $$;
drop trigger if exists pv_ingredient_created on public.ingredients;
create trigger pv_ingredient_created after insert on public.ingredients for each row execute function public.pv_ingredient_created();

-- ---------- disponibilidade ----------
-- p_variant vazio = produto sem variações. p_mult = quantas unidades.
create or replace function public.pv_stock_ok(p_stock boolean, p_item uuid, p_variant uuid, p_mult int default 1) returns boolean
language sql stable security definer set search_path = public as $$
  select not p_stock or not exists (
    select 1 from menu_recipes r join ingredients i on i.id = r.ingredient_id
    where r.item_id = p_item and (r.variant_id is null or r.variant_id = p_variant)
    group by i.id, i.qty
    having i.qty < sum(r.qty) * greatest(p_mult, 1))
$$;
revoke all on function public.pv_stock_ok(boolean,uuid,uuid,int) from public, anon, authenticated;

-- lista do cardápio com variações já filtradas (usada pelo cliente e pela equipe)
create or replace function public.pv_menu_items(p_kiosk uuid, p_category uuid) returns jsonb
language sql stable security definer set search_path = public as $$
  with k as (select stock_enabled s from kiosks where id = p_kiosk),
  its as (
    select i.*,
      (select jsonb_agg(jsonb_build_object('id',v.id,'name',v.name,'price',coalesce(v.price,i.price)) order by v.position, v.name)
         from menu_variants v where v.item_id = i.id and v.available and pv_stock_ok((select s from k), i.id, v.id)) vs,
      exists (select 1 from menu_variants v where v.item_id = i.id) has_v
    from menu_items i where i.kiosk_id = p_kiosk and i.category_id = p_category and i.available
  )
  select coalesce(jsonb_agg(jsonb_build_object('id',id,'name',name,'description',description,
            'price', case when has_v then (select min((x->>'price')::numeric) from jsonb_array_elements(vs) x) else price end,
            'photo',photo_url,'variants', case when has_v then vs else null end)
         order by position, name), '[]'::jsonb)
  from its
  where (has_v and vs is not null) or (not has_v and pv_stock_ok((select s from k), id, null))
$$;
revoke all on function public.pv_menu_items(uuid,uuid) from public, anon, authenticated;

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
    'categories', coalesce((select jsonb_agg(jsonb_build_object('id',c.id,'name',c.name,'items', pv_menu_items(k.id, c.id)) order by c.position)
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

-- cardápio para a equipe (lançar pedido): mesmo filtro do cliente
create or replace function public.pv_menu_staff(p_kiosk uuid) returns jsonb
language plpgsql stable security definer set search_path = public as $$
begin
  if not pv_is_member(p_kiosk) then raise exception 'sem_permissao'; end if;
  return coalesce((select jsonb_agg(jsonb_build_object('id',c.id,'name',c.name,'items', pv_menu_items(p_kiosk, c.id)) order by c.position)
     from menu_categories c where c.kiosk_id = p_kiosk),'[]'::jsonb);
end $$;
revoke all on function public.pv_menu_staff(uuid) from public, anon;
grant execute on function public.pv_menu_staff(uuid) to authenticated;

-- ---------- pedido: valida variação e desconta estoque ----------
-- Usado por pv_order (cliente) e pv_staff_order (equipe). O quiosque já está travado pelo order_seq,
-- então pedidos do mesmo quiosque entram um de cada vez.
create or replace function public.pv_order_lines(k kiosks, o orders, g guests, p_items jsonb) returns int
language plpgsql security definer set search_path = public as $$
declare it jsonb; mi menu_items; v menu_variants; q int; cnt int := 0; has_v boolean; nm text; pr numeric;
        need record; vid uuid;
begin
  create temp table if not exists _pv_lines(item_id uuid, variant_id uuid, name text, variant_name text, price numeric, qty int) on commit drop;
  truncate _pv_lines;
  for it in select * from jsonb_array_elements(p_items) loop
    q := least(greatest(coalesce((it->>'qty')::int,0),0),50);
    if q = 0 then continue; end if;
    select * into mi from menu_items where id = (it->>'id')::uuid and kiosk_id = k.id and available;
    if mi.id is null then continue; end if;   -- item apagado/esgotado manualmente: ignora (comportamento de antes)
    has_v := exists (select 1 from menu_variants where item_id = mi.id);
    v := null; nm := mi.name; pr := mi.price; vid := null;
    if has_v then
      begin vid := nullif(it->>'variant','')::uuid; exception when others then vid := null; end;
      select * into v from menu_variants where id = vid and item_id = mi.id;
      if v.id is null then raise exception 'escolha_variacao: %', mi.name; end if;
      if not v.available then raise exception 'esgotado: % · %', mi.name, v.name; end if;
      nm := mi.name || ' · ' || v.name; pr := coalesce(v.price, mi.price);
    end if;
    insert into _pv_lines values (mi.id, v.id, nm, v.name, pr, q);
  end loop;
  if not exists (select 1 from _pv_lines) then raise exception 'pedido_vazio'; end if;

  if k.stock_enabled then
    -- trava os ingredientes envolvidos (ordem fixa) e confere se dá para tudo
    perform 1 from ingredients where id in (
      select r.ingredient_id from _pv_lines l join menu_recipes r on r.item_id = l.item_id and (r.variant_id is null or r.variant_id = l.variant_id))
      order by id for update;
    for need in
      select i.id, i.qty, sum(r.qty * l.qty) n, min(l.name) nm
      from _pv_lines l
      join menu_recipes r on r.item_id = l.item_id and (r.variant_id is null or r.variant_id = l.variant_id)
      join ingredients i on i.id = r.ingredient_id
      group by i.id, i.qty
    loop
      if need.qty < need.n then raise exception 'esgotado: %', need.nm; end if;
      update ingredients set qty = qty - need.n where id = need.id;
      insert into stock_moves(kiosk_id, ingredient_id, delta, reason, order_id, by_name) values (k.id, need.id, -need.n, 'pedido', o.id, o.placed_by);
    end loop;
  end if;

  insert into order_items(kiosk_id, order_id, guest_id, menu_item_id, variant_id, variant_name, name, unit_price, qty)
    select k.id, o.id, g.id, l.item_id, l.variant_id, l.variant_name, l.name, l.price, l.qty from _pv_lines l;
  get diagnostics cnt = row_count;
  return cnt;
end $$;
revoke all on function public.pv_order_lines(kiosks,orders,guests,jsonb) from public, anon, authenticated;

create or replace function public.pv_order(p_guest uuid, p_secret text, p_items jsonb, p_ref text default null) returns int
language plpgsql security definer set search_path = public as $$
declare g guests; k kiosks; o orders; prev int;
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
  perform pv_order_lines(k, o, g, p_items);
  return o.number;
end $$;
grant execute on function public.pv_order(uuid,text,jsonb,text) to anon, authenticated;

create or replace function public.pv_staff_order(p_guest uuid, p_items jsonb, p_ref text default null) returns int
language plpgsql security definer set search_path = public as $$
declare g guests; k kiosks; o orders; prev int;
begin
  select * into g from guests where id = p_guest;
  if g.id is null or not pv_can_take_orders(g.kiosk_id) then raise exception 'sem_permissao'; end if;
  if g.paid then raise exception 'conta_fechada'; end if;
  if p_ref is not null then
    p_ref := left(p_ref, 64);
    select number into prev from orders where guest_id = g.id and client_ref = p_ref;
    if prev is not null then return prev; end if;
  end if;
  if jsonb_typeof(p_items) <> 'array' or jsonb_array_length(p_items) = 0 then raise exception 'pedido_vazio'; end if;
  if jsonb_array_length(p_items) > 60 then raise exception 'pedido_grande'; end if;
  update kiosks set order_seq = order_seq + 1 where id = g.kiosk_id returning * into k;
  if not pv_kiosk_active(k) then raise exception 'quiosque_inativo'; end if;
  begin
    insert into orders(kiosk_id, tab_id, guest_id, number, client_ref, placed_by)
      values (k.id, g.tab_id, g.id, k.order_seq, p_ref, pv_staff_name(k.id)) returning * into o;
  exception when unique_violation then
    select number into prev from orders where guest_id = g.id and client_ref = p_ref;
    return prev;
  end;
  perform pv_order_lines(k, o, g, p_items);
  return o.number;
end $$;
revoke all on function public.pv_staff_order(uuid,jsonb,text) from public, anon;
grant execute on function public.pv_staff_order(uuid,jsonb,text) to authenticated;

-- pedido cancelado devolve o que foi descontado (uma vez só)
create or replace function public.pv_order_canceled() returns trigger
language plpgsql security definer set search_path = public as $$
declare m record;
begin
  if new.status = 'canceled' and old.status is distinct from 'canceled'
     and not exists (select 1 from stock_moves where order_id = new.id and reason = 'cancelado') then
    for m in select ingredient_id, -sum(delta) d from stock_moves where order_id = new.id and reason = 'pedido' group by ingredient_id order by ingredient_id loop
      update ingredients set qty = qty + m.d where id = m.ingredient_id;
      insert into stock_moves(kiosk_id, ingredient_id, delta, reason, order_id, by_name) values (new.kiosk_id, m.ingredient_id, m.d, 'cancelado', new.id, pv_staff_name(new.kiosk_id));
    end loop;
  end if;
  return new;
end $$;
drop trigger if exists pv_order_canceled on public.orders;
create trigger pv_order_canceled after update of status on public.orders for each row execute function public.pv_order_canceled();

-- repor / zerar / ajustar (dono, administrador e cozinha)
create or replace function public.pv_stock_set(p_ingredient uuid, p_qty numeric default null, p_add numeric default null) returns numeric
language plpgsql security definer set search_path = public as $$
declare i ingredients; nq numeric; rs text;
begin
  select * into i from ingredients where id = p_ingredient for update;
  if i.id is null or not pv_can_stock(i.kiosk_id) then raise exception 'sem_permissao'; end if;
  if p_qty is null and p_add is null then raise exception 'quantidade_invalida'; end if;
  nq := coalesce(p_qty, i.qty + p_add);
  if nq < 0 or nq > 10000000 then raise exception 'quantidade_invalida'; end if;
  nq := round(nq, 3);
  if nq = i.qty then return nq; end if;
  rs := case when nq = 0 then 'zerado' when p_add is not null and p_add > 0 then 'reposicao' else 'ajuste' end;
  update ingredients set qty = nq where id = i.id;
  insert into stock_moves(kiosk_id, ingredient_id, delta, reason, by_name) values (i.kiosk_id, i.id, nq - i.qty, rs, pv_staff_name(i.kiosk_id));
  return nq;
end $$;
revoke all on function public.pv_stock_set(uuid,numeric,numeric) from public, anon;
grant execute on function public.pv_stock_set(uuid,numeric,numeric) to authenticated;

-- painel em tempo real
do $$ begin
  begin alter publication supabase_realtime add table public.ingredients; exception when others then null; end;
end $$;
