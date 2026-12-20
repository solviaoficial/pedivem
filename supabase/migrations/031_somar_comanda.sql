begin;
alter table public.kiosks add column if not exists accumulate_comanda boolean not null default false;
alter table public.order_items add column if not exists service_batch uuid,
  add column if not exists service_stage text check(service_stage in ('new','preparing','on_way','delivered')),
  add column if not exists batch_time timestamptz;

create table if not exists public.comanda_launch_refs(
  guest_id uuid not null references public.guests on delete cascade,
  ref text not null, order_id uuid not null references public.orders on delete cascade,
  primary key(guest_id,ref)
);
alter table public.comanda_launch_refs enable row level security;
revoke all on public.comanda_launch_refs from public,anon,authenticated;

create or replace function public.pv_set_accumulate_comanda(p_kiosk uuid,p_enabled boolean) returns void
language plpgsql security definer set search_path=public as $$
begin
  update kiosks set accumulate_comanda=p_enabled where id=p_kiosk and owner_id=auth.uid() and order_mode='comanda';
  if not found then raise exception 'sem_permissao'; end if;
end $$;
revoke all on function public.pv_set_accumulate_comanda(uuid,boolean) from public,anon;
grant execute on function public.pv_set_accumulate_comanda(uuid,boolean) to authenticated;

create or replace function public.pv_sync_comanda_stage(p_order uuid) returns void
language sql security definer set search_path=public as $$
  update orders set status=coalesce((select service_stage from order_items where order_id=p_order and service_stage is not null
    order by array_position(array['new','preparing','on_way','delivered'],service_stage) limit 1),'delivered'), updated_at=now()
    where id=p_order and status<>'canceled'
$$;
revoke all on function public.pv_sync_comanda_stage(uuid) from public,anon,authenticated;

do $$ begin
  if to_regprocedure('public.pv_staff_order_separate(uuid,jsonb,text)') is null then
    alter function public.pv_staff_order(uuid,jsonb,text) rename to pv_staff_order_separate;
  end if;
end $$;
revoke all on function public.pv_staff_order_separate(uuid,jsonb,text) from public,anon,authenticated;

create or replace function public.pv_staff_order(p_guest uuid,p_items jsonb,p_ref text default null) returns int
language plpgsql security definer set search_path=public as $$
declare g guests; k kiosks; o orders; n integer; batch uuid:=gen_random_uuid(); stage text;
begin
  select * into g from guests where id=p_guest;
  if g.id is null or not pv_can_take_orders(g.kiosk_id) then raise exception 'sem_permissao'; end if;
  select * into k from kiosks where id=g.kiosk_id for update;
  select * into g from guests where id=p_guest for update;
  if g.paid then raise exception 'conta_fechada'; end if;
  p_ref:=left(p_ref,64);
  if p_ref is not null then
    select ord.number into n from comanda_launch_refs r join orders ord on ord.id=r.order_id where r.guest_id=g.id and r.ref=p_ref;
    if found then return n; end if;
    select number into n from orders where guest_id=g.id and client_ref=p_ref;
    if found then return n; end if;
  end if;
  if k.order_mode<>'comanda' or not k.accumulate_comanda then return pv_staff_order_separate(p_guest,p_items,p_ref); end if;
  if not pv_kiosk_active(k) then raise exception 'quiosque_inativo'; end if;
  if jsonb_typeof(p_items) is distinct from 'array' or jsonb_array_length(p_items)=0 then raise exception 'pedido_vazio'; end if;
  if jsonb_array_length(p_items)>60 then raise exception 'pedido_grande'; end if;
  select * into o from orders where guest_id=g.id and tab_id=g.tab_id and placed_by is not null and status<>'canceled' order by number desc limit 1 for update;
  stage:=case when k.comanda_kitchen_enabled then 'new' else 'delivered' end;
  if o.id is null then
    n:=pv_staff_order_separate(p_guest,p_items,p_ref);
    select * into strict o from orders where guest_id=g.id and number=n;
  else
    -- Preserve o progresso dos itens que já estavam na conta antes de habilitar a soma.
    update order_items set service_batch=o.id,service_stage=o.status,batch_time=o.created_at where order_id=o.id and service_batch is null;
    perform pv_order_lines(k,o,g,p_items);
  end if;
  update order_items set service_batch=batch,service_stage=stage,batch_time=now() where order_id=o.id and service_batch is null;
  if p_ref is not null then insert into comanda_launch_refs values(g.id,p_ref,o.id); end if;
  perform pv_sync_comanda_stage(o.id);
  return o.number;
end $$;
revoke all on function public.pv_staff_order(uuid,jsonb,text) from public,anon;
grant execute on function public.pv_staff_order(uuid,jsonb,text) to authenticated;

create or replace function public.pv_step_comanda_batch(p_order uuid,p_batch uuid,p_to text) returns void
language plpgsql security definer set search_path=public as $$
declare o orders; prior text; m record;
begin
  select * into o from orders where id=p_order;
  if o.id is null or not pv_is_member(o.kiosk_id) then raise exception 'sem_permissao'; end if;
  perform 1 from kiosks where id=o.kiosk_id for update;
  perform 1 from guests where id=o.guest_id and not paid for update;
  if not found then raise exception 'conta_fechada'; end if;
  select * into o from orders where id=p_order for update;
  prior:=case p_to when 'preparing' then 'new' when 'on_way' then 'preparing' when 'delivered' then 'on_way' when 'canceled' then 'new' end;
  if o.status='canceled' or not exists(select 1 from order_items where order_id=o.id and service_batch=p_batch and service_stage=prior)
    then raise exception 'Lançamento já atualizado'; end if;
  if p_to='canceled' then
    if not exists(select 1 from order_items where order_id=o.id and service_batch<>p_batch) then
      update orders set status='canceled',updated_at=now() where id=o.id;
      return;
    end if;
    for m in select s.key::uuid ingredient,sum(s.value::numeric*i.qty) qty from order_items i
      cross join lateral jsonb_each_text(i.comanda_stock) s where i.order_id=o.id and i.service_batch=p_batch group by s.key order by s.key loop
      update ingredients set qty=qty+m.qty where id=m.ingredient and kiosk_id=o.kiosk_id;
      if found then insert into stock_moves(kiosk_id,ingredient_id,delta,reason,order_id,by_name)
        values(o.kiosk_id,m.ingredient,m.qty,'ajuste',o.id,pv_staff_name(o.kiosk_id)); end if;
    end loop;
    delete from order_items where order_id=o.id and service_batch=p_batch;
  else
    update order_items set service_stage=p_to where order_id=o.id and service_batch=p_batch and service_stage=prior;
  end if;
  perform pv_sync_comanda_stage(o.id);
end $$;
revoke all on function public.pv_step_comanda_batch(uuid,uuid,text) from public,anon;
grant execute on function public.pv_step_comanda_batch(uuid,uuid,text) to authenticated;

create or replace function public.pv_deleted_batch_line() returns trigger language plpgsql security definer set search_path=public as $$
begin
  perform pv_sync_comanda_stage(old.order_id);
  return null;
end $$;
create or replace trigger pv_deleted_batch_line after delete on public.order_items for each row
  when(old.service_batch is not null) execute function public.pv_deleted_batch_line();
commit;
