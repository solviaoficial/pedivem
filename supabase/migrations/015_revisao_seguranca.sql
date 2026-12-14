-- 015 · Revisão de segurança (Dez/2026)
-- Fecha brechas do tipo "mudar preço", "fingir conta paga", "spam de conta pedida",
-- "teste grátis infinito" e "consulta pesada" — sem mudar nada do que o painel usa.

-- 1) Higiene: ninguém de fora mexe em tabelas por SQL direto (o RLS já barrava; agora nem a permissão existe)
revoke truncate, trigger, references on all tables in schema public from anon, authenticated;
revoke all on public.platform_admins, public.deleted_accounts, public.heartbeat, public.kiosk_admin_notes from anon, authenticated;
revoke insert, update, delete on public.ai_usage from anon, authenticated;
revoke select, update, delete on public.leads from anon, authenticated;
grant insert on public.leads to anon, authenticated;
revoke update on public.kiosk_staff from anon, authenticated;
revoke insert on public.kiosk_staff from authenticated;
grant insert (kiosk_id, email, name, role) on public.kiosk_staff to authenticated;  -- user_id só via convite aceito
revoke execute on function public.pv_email_hash(text) from public, anon, authenticated;
do $$ declare f text; begin
  foreach f in array array['pv_guard_guest()','pv_guard_msg()','pv_kiosk_returning()','pv_staff_chat_before()','pv_message_author()'] loop
    if to_regprocedure('public.'||f) is not null then
      execute format('revoke execute on function public.%s from public, anon, authenticated', f);
    end if;
  end loop;
end $$;

-- 2) Equipe com o mínimo necessário. Contas, clientes e itens de pedido só mudam pelas
--    funções do sistema (fechar conta, cliente saiu), nunca por escrita direta.
revoke insert, update, delete on public.guests, public.order_items, public.tabs from authenticated;
revoke insert, update, delete on public.orders, public.requests, public.messages from authenticated;
grant update (status, updated_at) on public.orders to authenticated;      -- cozinha / cancelar pedido
grant update (status, taken_at) on public.requests to authenticated;      -- atender chamado / maquininha
grant insert (kiosk_id, tab_id, guest_id, sender, body) on public.messages to authenticated;
grant update (seen) on public.messages to authenticated;

do $$ declare t text; begin
  foreach t in array array['guests','order_items','tabs','orders','requests','messages'] loop
    execute format('drop policy if exists %I_member_all on public.%I', t, t);
    execute format('drop policy if exists %I_member_sel on public.%I', t, t);
    execute format('create policy %I_member_sel on public.%I for select to authenticated using (public.pv_is_member(kiosk_id))', t, t);
  end loop;
end $$;
drop policy if exists orders_member_upd on public.orders;
create policy orders_member_upd on public.orders for update to authenticated
  using (public.pv_is_member(kiosk_id)) with check (public.pv_is_member(kiosk_id));
drop policy if exists requests_member_upd on public.requests;
create policy requests_member_upd on public.requests for update to authenticated
  using (public.pv_is_member(kiosk_id)) with check (public.pv_is_member(kiosk_id));
drop policy if exists messages_member_upd on public.messages;
create policy messages_member_upd on public.messages for update to authenticated
  using (public.pv_is_member(kiosk_id)) with check (public.pv_is_member(kiosk_id));
-- resposta do quiosque: só como "kiosk", e só para uma conta deste quiosque
drop policy if exists messages_member_ins on public.messages;
create policy messages_member_ins on public.messages for insert to authenticated
  with check (
    sender = 'kiosk' and public.pv_is_member(kiosk_id)
    and exists (select 1 from public.tabs t where t.id = tab_id and t.kiosk_id = messages.kiosk_id)
    and (guest_id is null or exists (select 1 from public.guests g where g.id = guest_id and g.tab_id = messages.tab_id))
  );

-- 3) "Pedir a conta" não vira spam: uma conta pedida aberta por grupo e no máximo 3 por minuto
create or replace function public.pv_bill(p_guest uuid, p_secret text, p_all boolean) returns void
language plpgsql security definer set search_path = public as $$
declare g guests; ids uuid[];
begin
  g := pv_guest(p_guest, p_secret);
  if g.paid then raise exception 'conta_fechada'; end if;
  if p_all then select array_agg(id) into ids from guests where tab_id = g.tab_id and not paid;
  else select array_agg(id) into ids from guests where tab_id = g.tab_id and not paid and group_no = g.group_no; end if;
  if exists (select 1 from requests where tab_id = g.tab_id and kind = 'bill' and status = 'open' and guest_ids @> ids and ids @> guest_ids) then
    return;  -- já foi pedida, o quiosque já está avisado
  end if;
  if (select count(*) from requests where tab_id = g.tab_id and kind = 'bill' and created_at > now() - interval '1 minute') >= 3 then
    raise exception 'muitos_pedidos';
  end if;
  insert into requests(kiosk_id, tab_id, guest_id, kind, guest_ids) values (g.kiosk_id, g.tab_id, g.id, 'bill', ids);
end $$;
revoke all on function public.pv_bill(uuid,text,boolean) from public;
grant execute on function public.pv_bill(uuid,text,boolean) to anon, authenticated;

-- 4) Teste grátis não se repete criando outro quiosque na mesma conta
do $$
declare src text;
begin
  select pg_get_functiondef('public.pv_create_kiosk(text,text,text,text)'::regprocedure) into src;
  if src not ilike '%ja_tem_quiosque%' then
    src := replace(src, 'if auth.uid() is null then raise exception ''login_necessario''; end if;',
      'if auth.uid() is null then raise exception ''login_necessario''; end if; ' ||
      'if exists (select 1 from kiosks where owner_id = auth.uid()) then raise exception ''ja_tem_quiosque''; end if;');
    if src not ilike '%ja_tem_quiosque%' then raise exception 'pv_create_kiosk_nao_atualizada'; end if;
    execute src;
  end if;
end $$;

-- 5) Relatório com período máximo (evita consulta gigante de propósito)
do $$
declare src text;
begin
  select pg_get_functiondef('public.pv_report(uuid,date,date)'::regprocedure) into src;
  if src not ilike '%periodo_invalido%' then
    src := replace(src, 'if not pv_can_manage(p_kiosk) then raise exception ''sem_permissao''; end if;',
      'if not pv_can_manage(p_kiosk) then raise exception ''sem_permissao''; end if; ' ||
      'if p_from is null or p_to is null or p_to < p_from or p_to - p_from > 400 then raise exception ''periodo_invalido''; end if;');
    if src not ilike '%periodo_invalido%' then raise exception 'pv_report_nao_atualizada'; end if;
    execute src;
  end if;
end $$;
