begin;
alter table public.guests add column if not exists left_empty_at timestamptz;

create or replace function public.pv_close_empty_comanda(p_tab uuid,p_guests uuid[]) returns void
language plpgsql security definer set search_path=public as $$
declare t tabs; target_group integer; actual uuid[]; requested uuid[];
begin
  select * into t from tabs where id=p_tab;
  if t.id is null or not pv_can_manage(t.kiosk_id) then raise exception 'sem_permissao'; end if;
  perform 1 from kiosks where id=t.kiosk_id and order_mode='comanda' for update;
  if not found then raise exception 'Ative o modo comanda'; end if;
  perform 1 from guests where tab_id=t.id and not paid order by id for update;
  perform 1 from tabs where id=t.id and status='open' for update;
  if not found then raise exception 'Conta já encerrada'; end if;
  select group_no into target_group from guests where tab_id=t.id and id=p_guests[1] and not paid;
  select array_agg(id order by id) into actual from guests where tab_id=t.id and not paid and group_no=target_group;
  select array_agg(id order by id) into requested from unnest(p_guests) id;
  if actual is null or actual is distinct from requested then raise exception 'A conta mudou. Confira a comanda novamente'; end if;

  update orders set status='canceled',updated_at=now()
    where tab_id=t.id and guest_id=any(actual) and status<>'canceled';
  update guests set paid=true,paid_amount=0,paid_at=null,owed=0,left_unpaid=false,left_empty_at=now(),pending_group=null
    where tab_id=t.id and id=any(actual);
  update requests set status='done' where tab_id=t.id and status='open'
    and (case when cardinality(guest_ids)>0 then guest_ids <@ actual else guest_id=any(actual) end);
  if not exists(select 1 from guests where tab_id=t.id and not paid) then
    update tabs set status='closed',closed_at=now() where id=t.id;
    update requests set status='done' where tab_id=t.id and status='open';
  end if;
end $$;
revoke all on function public.pv_close_empty_comanda(uuid,uuid[]) from public,anon;
grant execute on function public.pv_close_empty_comanda(uuid,uuid[]) to authenticated;

-- Um lançamento que estava esperando o bloqueio do quiosque deve reler o encerramento.
create or replace function public.pv_check_empty_comanda() returns trigger
language plpgsql set search_path=public as $$
begin
  if exists(select 1 from guests where id=new.guest_id and left_empty_at is not null) then
    raise exception 'conta_fechada';
  end if;
  return new;
end $$;
create or replace trigger pv_check_empty_comanda before insert on public.orders
  for each row execute function public.pv_check_empty_comanda();
commit;
