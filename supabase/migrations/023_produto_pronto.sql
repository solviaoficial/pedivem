-- Como cada produto sai do estoque:
--   recipe = feito com ingredientes (receita)
--   unit   = produto pronto, vendido do jeito que chega (cerveja lata, água de coco, picolé):
--            o próprio produto vira um item do estoque e cada venda tira 1 unidade
--   none   = não controla estoque (ex.: gelo, água da casa)
begin;

alter table public.menu_items add column if not exists stock_mode text not null default 'recipe';
alter table public.menu_items drop constraint if exists menu_items_stock_mode_chk;
alter table public.menu_items add constraint menu_items_stock_mode_chk check (stock_mode in ('recipe','unit','none'));

-- liga o produto ao estoque do jeito escolhido; para "pronto" cria (ou reaproveita) o item de estoque
create or replace function public.pv_set_stock_mode(p_item uuid, p_mode text) returns jsonb
language plpgsql security definer set search_path = public as $$
declare it menu_items; v record; g uuid; nm text; n int := 0;
begin
  if p_mode not in ('recipe','unit','none') then raise exception 'modo_invalido'; end if;
  select * into it from menu_items where id = p_item for update;
  if it.id is null or not pv_can_manage(it.kiosk_id) then raise exception 'sem_permissao'; end if;
  update menu_items set stock_mode = p_mode where id = it.id;
  if p_mode = 'none' then
    delete from menu_recipes where item_id = it.id;
  elsif p_mode = 'unit' then
    create temp table if not exists _pv_keep(variant_id uuid, ingredient_id uuid) on commit drop;
    delete from _pv_keep where true;
    -- reaproveita o item de estoque se o produto já tinha "1 unidade de X" como receita
    insert into _pv_keep select r.variant_id, min(r.ingredient_id::text)::uuid from menu_recipes r join ingredients i on i.id = r.ingredient_id
      where r.item_id = it.id group by r.variant_id having count(*) = 1 and bool_and(r.qty = 1 and i.unit = 'un');
    delete from menu_recipes where item_id = it.id;
    if exists (select 1 from menu_variants where item_id = it.id) then
      for v in select id, name from menu_variants where item_id = it.id order by position loop
        nm := left(trim(it.name) || ' · ' || trim(v.name), 60);
        g := null; select ingredient_id into g from _pv_keep where variant_id = v.id;
        if g is null then select id into g from ingredients where kiosk_id = it.kiosk_id and lower(name) = lower(nm) limit 1; end if;
        if g is null then insert into ingredients(kiosk_id, name, unit, qty) values (it.kiosk_id, nm, 'un', 0) returning id into g; n := n + 1; end if;
        insert into menu_recipes(kiosk_id, item_id, variant_id, ingredient_id, qty) values (it.kiosk_id, it.id, v.id, g, 1);
      end loop;
    else
      nm := left(trim(it.name), 60);
      g := null; select ingredient_id into g from _pv_keep where variant_id is null;
      if g is null then select id into g from ingredients where kiosk_id = it.kiosk_id and lower(name) = lower(nm) limit 1; end if;
      if g is null then insert into ingredients(kiosk_id, name, unit, qty) values (it.kiosk_id, nm, 'un', 0) returning id into g; n := n + 1; end if;
      insert into menu_recipes(kiosk_id, item_id, variant_id, ingredient_id, qty) values (it.kiosk_id, it.id, null, g, 1);
    end if;
  end if;
  return jsonb_build_object('mode', p_mode, 'novos', n);
end $$;
revoke all on function public.pv_set_stock_mode(uuid, text) from public, anon;
grant execute on function public.pv_set_stock_mode(uuid, text) to authenticated;

commit;
