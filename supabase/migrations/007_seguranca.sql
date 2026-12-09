-- Pedivem 007 · segurança do guarda-sol: ninguém entra na conta de outro sem aceite,
-- e o quiosque é avisado quando chega gente nova num guarda-sol com conta parada.

alter table public.guests add column if not exists pending_group int;
alter table public.guests add column if not exists pending_at timestamptz;
alter table public.guests add column if not exists left_unpaid boolean not null default false;
alter table public.guests add column if not exists owed numeric(10,2);

do $$
declare c text;
begin
  for c in select conname from pg_constraint where conrelid = 'public.requests'::regclass and contype = 'c' and pg_get_constraintdef(oid) ilike '%kind%' loop
    execute format('alter table public.requests drop constraint %I', c);
  end loop;
end $$;
alter table public.requests add constraint requests_kind_chk check (kind in ('waiter','bill','check'));

-- última movimentação de um grupo (entrada, pedido, chamado ou mensagem)
create or replace function public.pv_group_activity(p_tab uuid, p_group int) returns timestamptz
language sql stable security definer set search_path = public as $$
  select greatest(
    (select max(created_at) from guests where tab_id = p_tab and group_no = p_group and not paid),
    (select max(o.created_at) from orders o join guests x on x.id = o.guest_id where o.tab_id = p_tab and x.group_no = p_group and not x.paid),
    (select max(r.created_at) from requests r join guests x on x.id = r.guest_id where r.tab_id = p_tab and x.group_no = p_group and not x.paid),
    (select max(m.created_at) from messages m join guests x on x.id = m.guest_id where m.tab_id = p_tab and x.group_no = p_group and not x.paid))
$$;
revoke all on function public.pv_group_activity(uuid,int) from public, anon, authenticated;

create or replace function public.pv_join(p_token text, p_name text, p_groups int[]) returns jsonb
language plpgsql security definer set search_path = public as $$
declare u umbrellas; k kiosks; t tabs; g guests; ng int; tgt int; stale uuid[];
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
  -- quer dividir com quem já está? vira pedido, que alguém do grupo precisa aceitar
  if p_groups is not null and array_length(p_groups,1) > 0 then
    tgt := p_groups[1];
    if exists(select 1 from guests where tab_id = t.id and not paid and group_no = tgt and id <> g.id) then
      update guests set pending_group = tgt, pending_at = now() where id = g.id returning * into g;
    end if;
  end if;
  -- conta parada há mais de 20 min neste guarda-sol: avisa o quiosque
  select array_agg(x.id) into stale from guests x
   where x.tab_id = t.id and not x.paid and x.group_no <> ng
     and coalesce(pv_group_activity(t.id, x.group_no), x.created_at) < now() - interval '20 minutes';
  if stale is not null and not exists(select 1 from requests where tab_id = t.id and kind = 'check' and status = 'open') then
    insert into requests(kiosk_id, tab_id, guest_id, kind, guest_ids) values (k.id, t.id, g.id, 'check', stale);
  end if;
  return jsonb_build_object('guest_id', g.id, 'secret', g.secret, 'pending', g.pending_group is not null);
end $$;

drop function if exists public.pv_regroup(uuid,text,int[]);
create or replace function public.pv_regroup(p_guest uuid, p_secret text, p_groups int[]) returns jsonb
language plpgsql security definer set search_path = public as $$
declare g guests; ng int; tgt int;
begin
  g := pv_guest(p_guest, p_secret);
  if p_groups is null or array_length(p_groups,1) is null then
    -- sair do grupo: conta só minha, na hora
    if exists(select 1 from guests where tab_id = g.tab_id and group_no = g.group_no and id <> g.id and not paid) then
      select coalesce(max(group_no),0)+1 into ng from guests where tab_id = g.tab_id;
      update guests set group_no = ng where id = g.id;
    end if;
    update guests set pending_group = null, pending_at = null where id = g.id;
    return jsonb_build_object('pending', false);
  end if;
  tgt := p_groups[1];
  if tgt = g.group_no then return jsonb_build_object('pending', false); end if;
  if not exists(select 1 from guests where tab_id = g.tab_id and group_no = tgt and not paid) then raise exception 'grupo_inexistente'; end if;
  update guests set pending_group = tgt, pending_at = now() where id = g.id;
  return jsonb_build_object('pending', true);
end $$;

create or replace function public.pv_answer_join(p_guest uuid, p_secret text, p_other uuid, p_ok boolean) returns void
language plpgsql security definer set search_path = public as $$
declare g guests; o guests;
begin
  g := pv_guest(p_guest, p_secret);
  if g.paid then raise exception 'conta_fechada'; end if;
  select * into o from guests where id = p_other and tab_id = g.tab_id and not paid and pending_group = g.group_no and pending_at > now() - interval '2 minutes' for update;
  if o.id is null then raise exception 'pedido_expirado'; end if;
  if p_ok then
    update guests set group_no = g.group_no, pending_group = null, pending_at = null where id = o.id;
  else
    update guests set pending_group = null, pending_at = null where id = o.id;
  end if;
end $$;
grant execute on function public.pv_answer_join(uuid,text,uuid,boolean) to anon, authenticated;
grant execute on function public.pv_regroup(uuid,text,int[]) to anon, authenticated;

-- equipe: quem foi embora sem pagar (fica registrado, não some)
create or replace function public.pv_mark_left(p_tab uuid, p_guests uuid[]) returns numeric
language plpgsql security definer set search_path = public as $$
declare t tabs; gid uuid; v numeric; total numeric := 0;
begin
  select * into t from tabs where id = p_tab;
  if t.id is null or not pv_is_member(t.kiosk_id) then raise exception 'sem_permissao'; end if;
  foreach gid in array p_guests loop
    select coalesce(sum(oi.unit_price*oi.qty),0) into v from order_items oi join orders o on o.id = oi.order_id where oi.guest_id = gid and o.status <> 'canceled';
    update guests set paid = true, paid_amount = 0, owed = v, left_unpaid = true, paid_at = now(), pending_group = null where id = gid and tab_id = p_tab and not paid;
    if found then total := total + v; end if;
  end loop;
  update orders set status = 'delivered', updated_at = now() where tab_id = p_tab and guest_id = any(p_guests) and status in ('new','preparing','on_way');
  update requests set status = 'done' where tab_id = p_tab and status = 'open' and (kind = 'check' or (kind = 'bill' and guest_ids && p_guests));
  if not exists(select 1 from guests where tab_id = p_tab and not paid) then
    update tabs set status = 'closed', closed_at = now() where id = p_tab;
    update requests set status = 'done' where tab_id = p_tab and status = 'open';
  end if;
  return total;
end $$;
revoke all on function public.pv_mark_left(uuid,uuid[]) from public, anon;
grant execute on function public.pv_mark_left(uuid,uuid[]) to authenticated;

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
    'pending', case when g.pending_group is not null and g.pending_at > now() - interval '2 minutes' then
        jsonb_build_object('group_no', g.pending_group, 'names', (select jsonb_agg(x.name order by x.created_at) from guests x where x.tab_id = t.id and not x.paid and x.group_no = g.pending_group and x.id <> g.id)) end,
    'pending_expired', g.pending_group is not null and g.pending_at <= now() - interval '2 minutes',
    'join_requests', coalesce((select jsonb_agg(jsonb_build_object('id',x.id,'name',x.name) order by x.pending_at) from guests x
        where x.tab_id = t.id and not x.paid and x.id <> g.id and x.pending_group = g.group_no and x.pending_at > now() - interval '2 minutes'),'[]'::jsonb),
    'bill_taken', exists(select 1 from requests r where r.tab_id = t.id and r.kind='bill' and r.status='open' and r.taken_at is not null and g.id = any(r.guest_ids)),
    'messages', coalesce((select jsonb_agg(jsonb_build_object('sender',m.sender,'body',m.body,'created_at',m.created_at) order by m.created_at)
       from messages m where m.tab_id = t.id and (m.guest_id = g.id or (m.sender='kiosk' and m.guest_id is null))),'[]'::jsonb)
  ) into res;
  return res;
end $$;

select 'ok' as resultado;
