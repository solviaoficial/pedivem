begin;
alter table public.kiosks add column if not exists comanda_nav_shortcut text not null default 'ajustes'
  check (comanda_nav_shortcut in ('ajustes','historico','estoque','guardasois','relatorios','equipe','assinatura'));

create or replace function public.pv_set_comanda_nav_shortcut(p_kiosk uuid,p_shortcut text) returns void
language plpgsql security definer set search_path=public as $$
begin
  update kiosks set comanda_nav_shortcut=p_shortcut
    where id=p_kiosk and owner_id=auth.uid() and order_mode='comanda' and not comanda_kitchen_enabled;
  if not found then raise exception 'Somente o dono pode escolher o atalho com a cozinha desativada'; end if;
end $$;
revoke all on function public.pv_set_comanda_nav_shortcut(uuid,text) from public,anon;
grant execute on function public.pv_set_comanda_nav_shortcut(uuid,text) to authenticated;
commit;
