-- Cadastro pela página inicial: o contato guarda também o e-mail da conta criada
begin;
alter table public.leads add column if not exists email text;
alter table public.leads drop constraint if exists leads_email_len;
alter table public.leads add constraint leads_email_len check (email is null or length(email) <= 200);
grant insert on public.leads to anon, authenticated;
commit;
