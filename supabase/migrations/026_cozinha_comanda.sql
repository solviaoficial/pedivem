begin;
alter table public.kiosks add column if not exists comanda_kitchen_enabled boolean not null default true;

create or replace function public.pv_set_comanda_kitchen(p_kiosk uuid, p_enabled boolean) returns void
language plpgsql security definer set search_path = public as $$
begin
  update kiosks set comanda_kitchen_enabled = p_enabled
    where id = p_kiosk and owner_id = auth.uid() and order_mode = 'comanda';
  if not found then raise exception 'sem_permissao'; end if;
end $$;
revoke all on function public.pv_set_comanda_kitchen(uuid,boolean) from public, anon;
grant execute on function public.pv_set_comanda_kitchen(uuid,boolean) to authenticated;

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
    insert into orders(kiosk_id, tab_id, guest_id, number, client_ref, placed_by, status)
      values (k.id, g.tab_id, g.id, k.order_seq, p_ref, pv_staff_name(k.id),
        case when k.order_mode = 'comanda' and not k.comanda_kitchen_enabled then 'delivered' else 'new' end) returning * into o;
  exception when unique_violation then
    select number into prev from orders where guest_id = g.id and client_ref = p_ref;
    return prev;
  end;
  perform pv_order_lines(k, o, g, p_items);
  return o.number;
end $$;
commit;
