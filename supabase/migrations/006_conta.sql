-- Pedivem 006 · conta pedida pelo cliente: etapa "maquininha a caminho"
alter table public.requests add column if not exists taken_at timestamptz;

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
    'bill_taken', exists(select 1 from requests r where r.tab_id = t.id and r.kind='bill' and r.status='open' and r.taken_at is not null and g.id = any(r.guest_ids)),
    'messages', coalesce((select jsonb_agg(jsonb_build_object('sender',m.sender,'body',m.body,'created_at',m.created_at) order by m.created_at)
       from messages m where m.tab_id = t.id and (m.guest_id = g.id or (m.sender='kiosk' and m.guest_id is null))),'[]'::jsonb)
  ) into res;
  return res;
end $$;

select 'ok' as resultado;
