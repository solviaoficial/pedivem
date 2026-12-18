begin;
-- A função base autentica o cliente e mantém a conta compartilhada como antes.
create or replace function public.pv_state(p_guest uuid,p_secret text) returns jsonb
language plpgsql security definer set search_path=public as $$
declare r jsonb; g guests;
begin
  r:=pv_state_base(p_guest,p_secret);
  select * into strict g from guests where id=p_guest;
  return r || jsonb_build_object('server_time',now(),
    'canceled',coalesce((select jsonb_agg(o.number order by o.number) from orders o join guests gg on gg.id=o.guest_id
      where o.tab_id=g.tab_id and gg.group_no=g.group_no and o.status='canceled' and o.updated_at>now()-interval '30 minutes'),'[]'),
    'qr_orders',coalesce((select jsonb_agg(jsonb_build_object('id',o.id,'number',o.number,'status',o.status,
      'items',(select jsonb_agg(jsonb_build_object('item',i.menu_item_id,'variant',i.variant_id,'name',i.name,'price',i.unit_price,'qty',i.qty) order by i.id)
               from order_items i where i.order_id=o.id)) order by o.number desc)
      from orders o join kiosks k on k.id=o.kiosk_id where o.guest_id=g.id and o.tab_id=g.tab_id
        and k.order_mode='qr' and o.placed_by is null and o.status<>'canceled' and not g.paid),'[]'));
end $$;

-- Cancelar e lançar o substituto na mesma transação também estorna a baixa original exata.
create or replace function public.pv_qr_change(p_guest uuid,p_secret text,p_order uuid,p_items jsonb) returns integer
language plpgsql security definer set search_path=public as $$
declare g guests; o orders; n integer; j jsonb; new_id uuid;
begin
  g:=pv_guest(p_guest,p_secret);
  perform 1 from kiosks where id=g.kiosk_id and order_mode='qr' for update;
  if not found then raise exception 'qr_indisponivel'; end if;
  perform 1 from guests where id=g.id and not paid for update;
  if not found then raise exception 'conta_fechada'; end if;
  select * into o from orders where id=p_order and guest_id=g.id and tab_id=g.tab_id and placed_by is null for update;
  if o.id is null or o.status='canceled' then raise exception 'pedido_indisponivel'; end if;
  if o.status not in ('new','preparing') then raise exception 'pedido_saiu'; end if;
  if not exists(select 1 from tabs where id=g.tab_id and status='open') then raise exception 'conta_fechada'; end if;
  if jsonb_typeof(p_items) is distinct from 'array' then raise exception 'pedido_invalido'; end if;
  update orders set status='canceled',updated_at=now() where id=o.id;
  if jsonb_array_length(p_items)=0 then return null; end if;
  n:=pv_order(g.id,p_secret,p_items,null);
  select id into strict new_id from orders where kiosk_id=g.kiosk_id and number=n;
  -- O cardápio pode mudar enquanto o cliente edita. Exija todos os itens pelo preço exibido.
  if (select count(*) from order_items where order_id=new_id)<>jsonb_array_length(p_items) then raise exception 'cardapio_mudou'; end if;
  for j in select * from jsonb_array_elements(p_items) loop
    if not exists(select 1 from order_items where order_id=new_id and menu_item_id=(j->>'id')::uuid
      and variant_id is not distinct from (j->>'variant')::uuid and qty=(j->>'qty')::integer and unit_price=(j->>'price')::numeric)
    then raise exception 'cardapio_mudou'; end if;
  end loop;
  return n;
end $$;
revoke all on function public.pv_qr_change(uuid,text,uuid,jsonb) from public;
grant execute on function public.pv_qr_change(uuid,text,uuid,jsonb) to anon,authenticated;

create or replace function public.pv_kitchen_cancel_qr(p_order uuid) returns void
language plpgsql security definer set search_path=public as $$
declare o orders;
begin
  select * into o from orders where id=p_order;
  if o.id is null or not (pv_can_manage(o.kiosk_id) or exists(select 1 from kiosk_staff where kiosk_id=o.kiosk_id and user_id=auth.uid() and role='cozinha'))
    then raise exception 'sem_permissao'; end if;
  perform 1 from kiosks where id=o.kiosk_id and order_mode='qr' for update;
  if not found then raise exception 'qr_indisponivel'; end if;
  perform 1 from guests where id=o.guest_id and not paid for update;
  if not found then raise exception 'conta_fechada'; end if;
  update orders set status='canceled',updated_at=now() where id=o.id and placed_by is null and status in ('new','preparing','on_way','delivered')
    and exists(select 1 from tabs where id=o.tab_id and status='open');
  if not found then raise exception 'pedido_indisponivel'; end if;
end $$;
revoke all on function public.pv_kitchen_cancel_qr(uuid) from public,anon;
grant execute on function public.pv_kitchen_cancel_qr(uuid) to authenticated;

-- Um painel aberto antes da atualização também deve respeitar o cancelamento.
create or replace function public.pv_keep_qr_canceled() returns trigger language plpgsql set search_path=public as $$
begin
  raise exception 'Pedido já cancelado. Atualize a cozinha.';
end $$;
drop trigger if exists pv_keep_qr_canceled on public.orders;
create trigger pv_keep_qr_canceled before update of status on public.orders for each row
  when (old.status='canceled' and new.status<>'canceled' and old.placed_by is null)
  execute function public.pv_keep_qr_canceled();

-- Compartilha o bloqueio da conta com pagamentos e saídas sem pagamento.
do $apply$
declare fn regprocedure; src text; guard text:='if exists(select 1 from kiosks where id=t.kiosk_id and order_mode=''comanda'') then';
begin
  foreach fn in array array['public.pv_close_guests(uuid,uuid[])'::regprocedure,'public.pv_mark_left(uuid,uuid[])'::regprocedure] loop
    src:=pg_get_functiondef(fn);
    if strpos(src,guard)>0 then execute replace(src,guard,'if t.status=''open'' then');
    elsif strpos(src,'perform 1 from guests where tab_id=p_tab and id=any(p_guests) order by id for update')=0 then raise exception 'Fechamento divergente';
    end if;
  end loop;
end $apply$;
commit;
