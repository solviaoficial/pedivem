-- 012 · Administração por quiosque e identificação das respostas no chat
-- Execute após 011_leituras.sql.
begin;

alter table public.kiosk_staff drop constraint if exists kiosk_staff_role_check;
alter table public.kiosk_staff add constraint kiosk_staff_role_check
  check (role in ('garcom','cozinha','admin'));

-- A gestão local não altera pv_is_admin() da plataforma nem pv_is_owner().
create or replace function public.pv_can_manage(k uuid) returns boolean
language sql stable security definer set search_path = public as $$
  select public.pv_is_owner(k) or exists (
    select 1 from public.kiosk_staff s
    where s.kiosk_id = k and s.user_id = auth.uid() and s.role = 'admin'
  )
$$;
revoke all on function public.pv_can_manage(uuid) from public, anon;
grant execute on function public.pv_can_manage(uuid) to authenticated;

-- Para novos administradores, conferir o endereço atual e confirmado no Auth.
create or replace function public.pv_accept_invites() returns int
language plpgsql security definer set search_path = public as $$
declare n int;
begin
  if auth.uid() is null then return 0; end if;
  update public.kiosk_staff s set user_id = auth.uid()
   where s.user_id is null and lower(s.email) = lower(coalesce(auth.jwt()->>'email',''))
     and (s.role <> 'admin' or exists (
       select 1 from auth.users u where u.id = auth.uid()
         and u.email_confirmed_at is not null and lower(u.email) = lower(s.email)
     ));
  get diagnostics n = row_count;
  return n;
end $$;

drop policy if exists staff_manage_sel on public.kiosk_staff;
create policy staff_manage_sel on public.kiosk_staff for select to authenticated
  using (public.pv_can_manage(kiosk_id));
drop policy if exists staff_manage_ins on public.kiosk_staff;
create policy staff_manage_ins on public.kiosk_staff for insert to authenticated
  with check (user_id is null and public.pv_can_manage(kiosk_id));
drop policy if exists staff_manage_del on public.kiosk_staff;
create policy staff_manage_del on public.kiosk_staff for delete to authenticated
  using (user_id is distinct from auth.uid() and public.pv_can_manage(kiosk_id));

-- Restringir as colunas editáveis aos dados públicos do estabelecimento (002).
-- Um GRANT de tabela prevalece sobre a restrição por coluna.
revoke update on public.kiosks from authenticated, anon;
revoke update (billing_method) on public.kiosks from authenticated, anon;
grant update (name, slug, city, whatsapp) on public.kiosks to authenticated;
do $$
begin
  if exists (
    select 1 from information_schema.columns c where c.table_schema='public'
      and c.table_name='kiosks' and c.column_name not in ('name','slug','city','whatsapp')
      and has_column_privilege('authenticated','public.kiosks',c.column_name,'UPDATE')
  ) then raise exception 'colunas_protegidas_com_permissao_de_edicao'; end if;
end $$;
drop policy if exists kiosks_manage_upd on public.kiosks;
create policy kiosks_manage_upd on public.kiosks for update to authenticated
  using (public.pv_can_manage(id)) with check (public.pv_can_manage(id));

do $$
declare t text;
begin
  foreach t in array array['umbrellas','menu_categories','menu_items'] loop
    execute format('drop policy if exists %I_manage_all on public.%I', t, t);
    execute format('create policy %I_manage_all on public.%I for all to authenticated using (public.pv_can_manage(kiosk_id)) with check (public.pv_can_manage(kiosk_id))', t, t);
  end loop;
end $$;

-- Fotos do cardápio, limitadas à pasta do quiosque.
drop policy if exists menu_photos_ins on storage.objects;
create policy menu_photos_ins on storage.objects for insert to authenticated
  with check (bucket_id = 'menu' and exists(select 1 from public.kiosks k where k.id::text = (storage.foldername(objects.name))[1] and public.pv_can_manage(k.id)));
drop policy if exists menu_photos_upd on storage.objects;
create policy menu_photos_upd on storage.objects for update to authenticated
  using (bucket_id = 'menu' and exists(select 1 from public.kiosks k where k.id::text = (storage.foldername(objects.name))[1] and public.pv_can_manage(k.id)));
drop policy if exists menu_photos_del on storage.objects;
create policy menu_photos_del on storage.objects for delete to authenticated
  using (bucket_id = 'menu' and exists(select 1 from public.kiosks k where k.id::text = (storage.foldername(objects.name))[1] and public.pv_can_manage(k.id)));

create or replace function public.pv_report(p_kiosk uuid, p_from date, p_to date) returns jsonb
language plpgsql stable security definer set search_path = public as $$
declare res jsonb; tz text := 'America/Sao_Paulo';
begin
  if not pv_can_manage(p_kiosk) then raise exception 'sem_permissao'; end if;
  select jsonb_build_object(
    'days', coalesce((select jsonb_agg(jsonb_build_object('day',d::date,'revenue',coalesce(r.rev,0),'orders',coalesce(o.n,0),'people',coalesce(r.ppl,0)) order by d)
       from generate_series(p_from, p_to, interval '1 day') d
       left join (select (paid_at at time zone tz)::date as dia, sum(paid_amount) rev, count(*) ppl from guests
                  where kiosk_id = p_kiosk and paid and paid_at >= (p_from::timestamp at time zone tz) and paid_at < ((p_to+1)::timestamp at time zone tz) group by 1) r on r.dia = d::date
       left join (select (created_at at time zone tz)::date as dia, count(*) n from orders
                  where kiosk_id = p_kiosk and status <> 'canceled' and created_at >= (p_from::timestamp at time zone tz) and created_at < ((p_to+1)::timestamp at time zone tz) group by 1) o on o.dia = d::date),'[]'::jsonb),
    'items', coalesce((select jsonb_agg(x order by (x->>'revenue')::numeric desc) from (
       select jsonb_build_object('name',oi.name,'qty',sum(oi.qty),'revenue',sum(oi.qty*oi.unit_price)) x
         from order_items oi join orders o on o.id = oi.order_id
        where o.kiosk_id = p_kiosk and o.status <> 'canceled' and o.created_at >= (p_from::timestamp at time zone tz) and o.created_at < ((p_to+1)::timestamp at time zone tz)
        group by oi.name order by sum(oi.qty*oi.unit_price) desc limit 15) s),'[]'::jsonb)
  ) into res;
  return res;
end $$;
revoke all on function public.pv_report(uuid,date,date) from public, anon;
grant execute on function public.pv_report(uuid,date,date) to authenticated;

-- O servidor registra o nome e a função vigentes no momento do envio.
-- Mensagens anteriores ficam sem autor individual.
alter table public.messages add column if not exists author_name text;
alter table public.messages add column if not exists author_role text;

create or replace function public.pv_message_author() returns trigger
language plpgsql security definer set search_path = public as $$
begin
  if tg_op = 'UPDATE' then
    if new.sender <> old.sender or new.kiosk_id <> old.kiosk_id or new.tab_id <> old.tab_id
       or new.body <> old.body then
      raise exception 'mensagem_inalteravel';
    end if;
    new.author_name := old.author_name;
    new.author_role := old.author_role;
    return new;
  end if;
  if not exists (select 1 from public.tabs t where t.id = new.tab_id and t.kiosk_id = new.kiosk_id)
    or (new.guest_id is not null and not exists (
      select 1 from public.guests g where g.id = new.guest_id and g.tab_id = new.tab_id and g.kiosk_id = new.kiosk_id
    )) then raise exception 'conversa_invalida'; end if;

  new.author_name := null;
  new.author_role := null;
  if new.sender = 'kiosk' then
    select coalesce(nullif(trim(k.owner_name),''),k.name), 'owner'
      into new.author_name, new.author_role from public.kiosks k
     where k.id = new.kiosk_id and k.owner_id = auth.uid();
    if not found then
      select s.name, s.role into new.author_name, new.author_role
        from public.kiosk_staff s where s.kiosk_id = new.kiosk_id and s.user_id = auth.uid()
       order by (s.role = 'admin') desc, s.created_at limit 1;
    end if;
  end if;
  return new;
end $$;
revoke all on function public.pv_message_author() from public, anon, authenticated;
drop trigger if exists pv_message_author on public.messages;
create trigger pv_message_author before insert or update on public.messages
  for each row execute function public.pv_message_author();

-- Mesma consulta de 007. A função pública de 008 continua tratando cancelamentos.
create or replace function public.pv_state_base(p_guest uuid, p_secret text) returns jsonb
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
    'messages', coalesce((select jsonb_agg(jsonb_build_object('sender',m.sender,'author_name',m.author_name,'author_role',m.author_role,'body',m.body,'created_at',m.created_at) order by m.created_at)
       from messages m where m.tab_id = t.id and (m.guest_id = g.id or (m.sender='kiosk' and m.guest_id is null))),'[]'::jsonb)
  ) into res;
  return res;
end $$;
revoke execute on function public.pv_state_base(uuid,text) from anon, authenticated, public;

commit;
select 'ok' as resultado;
