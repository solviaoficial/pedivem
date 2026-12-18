begin;

-- A receita pode mudar depois da venda. Guarde a baixa por unidade da linha.
alter table public.order_items add column if not exists comanda_stock jsonb;

create or replace function public.pv_capture_comanda_stock() returns trigger
language plpgsql security definer set search_path = public as $$
begin
  if exists (select 1 from kiosks where id=new.kiosk_id and order_mode='comanda') then
    select coalesce(jsonb_object_agg(s.ingredient_id,s.qty),'{}'::jsonb) into new.comanda_stock
    from (select r.ingredient_id,sum(r.qty) qty from menu_recipes r
      join kiosks k on k.id=r.kiosk_id and k.stock_enabled
      where r.item_id=new.menu_item_id and (r.variant_id is null or r.variant_id=new.variant_id)
      group by r.ingredient_id) s;
  end if;
  return new;
end $$;
revoke all on function public.pv_capture_comanda_stock() from public, anon, authenticated;
drop trigger if exists pv_capture_comanda_stock on public.order_items;
create trigger pv_capture_comanda_stock before insert on public.order_items for each row execute function public.pv_capture_comanda_stock();

-- Pedidos antigos registravam a baixa por pedido. Quando havia só uma linha a atribuição é exata.
update public.order_items l set comanda_stock=coalesce((select jsonb_object_agg(s.ingredient_id,s.qty)
  from (select ingredient_id,-sum(delta)/l.qty qty from public.stock_moves where order_id=l.order_id and reason='pedido' group by ingredient_id) s),'{}')
from public.orders o join public.guests g on g.id=o.guest_id
where to_regprocedure('public.pv_edit_comanda_item(uuid,integer,integer,uuid,uuid)') is null
  and o.id=l.order_id and not g.paid and o.status<>'canceled' and l.comanda_stock is null
  and not exists (select 1 from public.order_items other where other.order_id=o.id and other.id<>l.id)
  and not exists (select 1 from public.stock_moves where order_id=o.id and reason='ajuste');

create or replace function public.pv_edit_comanda_item(p_line uuid,p_expected integer,p_units integer,p_product uuid default null,p_variant uuid default null)
returns boolean language plpgsql security definer set search_path = public as $$
declare l order_items; o orders; k kiosks; g guests; m record; last_line boolean; review_stock boolean:=false;
begin
  select * into l from order_items where id=p_line;
  if l.id is null or not pv_can_manage(l.kiosk_id) then raise exception 'Item indisponível'; end if;
  select * into k from kiosks where id=l.kiosk_id for update;
  if k.order_mode<>'comanda' then raise exception 'Ative o modo comanda'; end if;
  select * into g from guests where id=l.guest_id for update;
  select * into o from orders where id=l.order_id for update;
  select * into l from order_items where id=p_line for update;
  if g.id is null or g.paid or o.status='canceled' or not exists(select 1 from tabs where id=o.tab_id and status='open')
    then raise exception 'Esta conta já foi encerrada ou o pedido foi cancelado'; end if;
  if l.id is null or l.qty is distinct from p_expected or p_units is null or p_units not between 1 and l.qty
    then raise exception 'O item mudou. Confira a comanda e tente novamente'; end if;
  last_line:=p_units=l.qty and not exists(select 1 from order_items where order_id=o.id and id<>l.id);
  if last_line then
    update orders set status='canceled',updated_at=now() where id=o.id;
  else
    for m in select key::uuid ingredient,value::numeric*p_units qty from jsonb_each_text(l.comanda_stock) order by key loop
      update ingredients set qty=qty+m.qty where id=m.ingredient and kiosk_id=k.id;
      if found then
        insert into stock_moves(kiosk_id,ingredient_id,delta,reason,order_id,by_name)
          values(k.id,m.ingredient,m.qty,'ajuste',o.id,pv_staff_name(k.id));
      end if;
    end loop;
    review_stock:=l.comanda_stock is null and exists(select 1 from stock_moves where order_id=o.id and reason='pedido');
    if p_units=l.qty then delete from order_items where id=l.id;
    else update order_items set qty=qty-p_units where id=l.id; end if;
  end if;
  if p_product is not null then
    perform pv_staff_order(g.id,jsonb_build_array(jsonb_build_object('id',p_product,'variant',p_variant,'qty',p_units)),null);
  end if;
  return review_stock;
end $$;
revoke all on function public.pv_edit_comanda_item(uuid,integer,integer,uuid,uuid) from public,anon;
grant execute on function public.pv_edit_comanda_item(uuid,integer,integer,uuid,uuid) to authenticated;

-- O cancelamento integral devolve apenas o saldo ainda baixado.
create or replace function public.pv_order_canceled() returns trigger
language plpgsql security definer set search_path = public as $$
declare m record;
begin
  if new.status = 'canceled' and old.status is distinct from 'canceled'
     and not exists (select 1 from stock_moves where order_id = new.id and reason = 'cancelado') then
    for m in select ingredient_id, -sum(delta) d from stock_moves where order_id = new.id and reason in ('pedido','ajuste') group by ingredient_id having sum(delta)<0 order by ingredient_id loop
      update ingredients set qty = qty + m.d where id = m.ingredient_id;
      insert into stock_moves(kiosk_id, ingredient_id, delta, reason, order_id, by_name) values (new.kiosk_id, m.ingredient_id, m.d, 'cancelado', new.id, pv_staff_name(new.kiosk_id));
    end loop;
  end if;
  return new;
end $$;

-- Trave a conta antes de calcular o valor recebido ou devido, preservando as rotinas instaladas.
do $apply$
declare fn regprocedure; src text; anchor text:='  foreach gid in array p_guests loop'; locking text:=$lock$  if exists(select 1 from kiosks where id=t.kiosk_id and order_mode='comanda') then
    perform 1 from guests where tab_id=p_tab and id=any(p_guests) order by id for update;
  end if;
$lock$;
begin
  foreach fn in array array['public.pv_close_guests(uuid,uuid[])'::regprocedure,'public.pv_mark_left(uuid,uuid[])'::regprocedure] loop
    src:=pg_get_functiondef(fn);
    if strpos(src,locking)=0 then
      if strpos(src,anchor)=0 then raise exception 'Fechamento divergente'; end if;
      execute replace(src,anchor,locking||anchor);
    end if;
  end loop;
end $apply$;
commit;
