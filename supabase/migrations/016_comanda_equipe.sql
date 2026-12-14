-- 016 · Comanda pela equipe: garçom, administrador ou dono lança pedido para cliente sem internet
alter table public.orders add column if not exists placed_by text;   -- nome de quem lançou (vazio = o próprio cliente pelo QR)

-- quem pode lançar pedido: dono, administrador e garçom (a cozinha não)
create or replace function public.pv_can_take_orders(k uuid) returns boolean
language sql stable security definer set search_path = public as $$
  select public.pv_is_owner(k) or exists (
    select 1 from public.kiosk_staff s where s.kiosk_id = k and s.user_id = auth.uid() and s.role in ('garcom','admin'))
$$;
revoke all on function public.pv_can_take_orders(uuid) from public, anon;
grant execute on function public.pv_can_take_orders(uuid) to authenticated;

create or replace function public.pv_staff_name(k uuid) returns text
language sql stable security definer set search_path = public as $$
  select coalesce(
    (select s.name from public.kiosk_staff s where s.kiosk_id = k and s.user_id = auth.uid() limit 1),
    (select nullif(btrim(split_part(x.owner_name,' ',1)),'') from public.kiosks x where x.id = k and x.owner_id = auth.uid()),
    'Quiosque')
$$;
revoke all on function public.pv_staff_name(uuid) from public, anon;

-- abre (ou reaproveita) a comanda do guarda-sol e cria o cliente sem celular
create or replace function public.pv_staff_guest(p_umbrella uuid, p_name text, p_group int default null) returns uuid
language plpgsql security definer set search_path = public as $$
declare u umbrellas; k kiosks; t tabs; g guests; ng int; nm text;
begin
  select * into u from umbrellas where id = p_umbrella;
  if u.id is null or not pv_can_take_orders(u.kiosk_id) then raise exception 'sem_permissao'; end if;
  select * into k from kiosks where id = u.kiosk_id;
  if not pv_kiosk_active(k) then raise exception 'quiosque_inativo'; end if;
  nm := left(btrim(coalesce(p_name,'')), 20);
  if char_length(nm) < 1 then nm := 'Cliente'; end if;
  select * into t from tabs where umbrella_id = u.id and status = 'open' for update;
  if t.id is null then
    insert into tabs(kiosk_id, umbrella_id) values (k.id, u.id) returning * into t;
  end if;
  if p_group is not null and exists (select 1 from guests where tab_id = t.id and group_no = p_group and not paid) then
    ng := p_group;                                   -- entra na mesma conta de quem já está lá
  else
    select coalesce(max(group_no),0)+1 into ng from guests where tab_id = t.id;   -- conta separada
  end if;
  insert into guests(kiosk_id, tab_id, name, group_no) values (k.id, t.id, nm, ng) returning * into g;
  return g.id;
end $$;
revoke all on function public.pv_staff_guest(uuid,text,int) from public, anon;
grant execute on function public.pv_staff_guest(uuid,text,int) to authenticated;

-- lança o pedido na conta do cliente; preço sempre do cardápio
create or replace function public.pv_staff_order(p_guest uuid, p_items jsonb, p_ref text default null) returns int
language plpgsql security definer set search_path = public as $$
declare g guests; k kiosks; o orders; it jsonb; mi menu_items; q int; cnt int := 0; prev int;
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
  for it in select * from jsonb_array_elements(p_items) loop
    select * into mi from menu_items where id = (it->>'id')::uuid and kiosk_id = k.id and available;
    q := least(greatest(coalesce((it->>'qty')::int,0),0),50);
    if mi.id is not null and q > 0 then
      insert into order_items(kiosk_id, order_id, guest_id, menu_item_id, name, unit_price, qty)
        values (k.id, o.id, g.id, mi.id, mi.name, mi.price, q);
      cnt := cnt + 1;
    end if;
  end loop;
  if cnt = 0 then raise exception 'pedido_vazio'; end if;
  return o.number;
end $$;
revoke all on function public.pv_staff_order(uuid,jsonb,text) from public, anon;
grant execute on function public.pv_staff_order(uuid,jsonb,text) to authenticated;
