-- Guarda-sóis sem o limite antigo de 50 (mapa agora vai até 40 colunas x 26 fileiras = 1.040)
begin;

-- quantos guarda-sóis por fileira, do mesmo jeito que o painel monta no cadastro
create or replace function public.pv_grid_w(n int) returns int language sql immutable as $$
  select case when coalesce(n,10) <= 10 then 10 else least(40, greatest(10, ceil(sqrt(n * 2.0))::int)) end
$$;

-- quiosques criados pelo administrador: troca o teto de 50 por 1000 e usa a mesma grade
do $$ declare d text;
begin
  select pg_get_functiondef('public.pv_seed_kiosk(uuid,text,text,text,text,int,text,int)'::regprocedure) into d;
  d := replace(d, 'least(coalesce(p_umbrellas,10), 50)', 'least(coalesce(p_umbrellas,10), 1000)');
  d := replace(d, '(i-1) % 10, (i-1) / 10', '(i-1) % pv_grid_w(p_umbrellas), (i-1) / pv_grid_w(p_umbrellas)');
  if position('1000)' in d) = 0 or position('pv_grid_w' in d) = 0 then raise exception 'pv_seed_kiosk mudou, revise a migração'; end if;
  execute d;
end $$;

commit;
