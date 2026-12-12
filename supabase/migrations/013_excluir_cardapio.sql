-- 013 · Prévia e exclusão atômica do cardápio. Instalar este arquivo não exclui dados.
begin;
create or replace function public.pv_clear_menu(
  p_kiosk uuid, p_version text default null, p_confirmation text default null
) returns jsonb
language plpgsql security invoker set search_path = '' set lock_timeout = '3s' as $$
declare
  cats uuid[];
  items uuid[];
  cat_hash text;
  item_hash text;
  snapshot text;
  summary jsonb;
  affected int;
begin
  if not public.pv_can_manage(p_kiosk) then raise exception 'sem_permissao'; end if;
  if (p_version is not null or p_confirmation is not null)
     and (p_version is null or p_confirmation is distinct from 'EXCLUIR') then
    raise exception 'confirmacao_invalida';
  end if;

  -- A prévia e a confirmação são transações separadas. Os bloqueios só duram esta chamada.
  -- Calcular a versão no servidor inclui esgotados, itens sem categoria e listas paginadas.
  select coalesce(array_agg(c.id),'{}'::uuid[]),
         coalesce(string_agg(md5(to_jsonb(c)::text),'' order by c.id),'')
    into cats, cat_hash
    from (select * from public.menu_categories where kiosk_id=p_kiosk order by id for update) c;
  select coalesce(array_agg(i.id),'{}'::uuid[]),
         coalesce(string_agg(md5(to_jsonb(i)::text),'' order by i.id),'')
    into items, item_hash
    from (select * from public.menu_items where kiosk_id=p_kiosk order by id for update) i;
  snapshot := md5(p_kiosk::text || ':' || auth.uid()::text || ':' || cat_hash || ':' || item_hash);
  summary := jsonb_build_object('items',cardinality(items),'categories',cardinality(cats),'version',snapshot);
  if p_version is null then return summary; end if;
  if p_version is distinct from snapshot then raise exception 'cardapio_alterado'; end if;

  -- Os itens de pedidos guardam nome, preço e quantidade. A FK apenas solta a referência.
  delete from public.menu_items where kiosk_id=p_kiosk and id=any(items);
  get diagnostics affected = row_count;
  if affected <> cardinality(items) then raise exception 'cardapio_alterado'; end if;
  delete from public.menu_categories where kiosk_id=p_kiosk and id=any(cats);
  get diagnostics affected = row_count;
  if affected <> cardinality(cats)
     or exists(select 1 from public.menu_items where kiosk_id=p_kiosk)
     or exists(select 1 from public.menu_categories where kiosk_id=p_kiosk) then
    raise exception 'cardapio_alterado';
  end if;
  return summary || jsonb_build_object('cleared',true);
end $$;
revoke all on function public.pv_clear_menu(uuid,text,text) from public, anon;
grant execute on function public.pv_clear_menu(uuid,text,text) to authenticated;
commit;
select 'ok' as resultado;
