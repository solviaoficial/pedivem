-- Pedivem 005 · nomes livres para os guarda-sóis (até 8 caracteres)
do $$
declare c text;
begin
  for c in select conname from pg_constraint where conrelid = 'public.umbrellas'::regclass and contype = 'c' and pg_get_constraintdef(oid) ilike '%code%' loop
    execute format('alter table public.umbrellas drop constraint %I', c);
  end loop;
end $$;
alter table public.umbrellas add constraint umbrellas_code_len check (char_length(btrim(code)) between 1 and 8);
select 'ok' as resultado;
