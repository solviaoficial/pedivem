-- 009 · área do administrador da plataforma (Kevyn)

create table if not exists public.platform_admins (
  email text primary key,
  created_at timestamptz not null default now()
);
alter table public.platform_admins enable row level security;
insert into public.platform_admins(email) values ('kevaofreo@gmail.com') on conflict do nothing;

-- só vale com e-mail confirmado: ninguém vira admin só por cadastrar o e-mail
create or replace function public.pv_is_admin() returns boolean
language sql stable security definer set search_path = public, auth as $$
  select exists (
    select 1 from public.platform_admins a join auth.users u on lower(u.email) = lower(a.email)
    where u.id = auth.uid() and u.email_confirmed_at is not null)
$$;
revoke all on function public.pv_is_admin() from public, anon;
grant execute on function public.pv_is_admin() to authenticated, service_role;

alter table public.kiosks add column if not exists owner_name text;
-- anotações do admin ficam fora da tabela kiosks (o dono lê kiosks; isto ele não lê)
create table if not exists public.kiosk_admin_notes (
  kiosk_id uuid primary key references public.kiosks(id) on delete cascade,
  note text,
  updated_at timestamptz not null default now()
);
alter table public.kiosk_admin_notes enable row level security;
alter table public.kiosks add column if not exists created_by_admin boolean not null default false;

-- cria o quiosque já pronto para um dono convidado (usado pela função de servidor "admin")
create or replace function public.pv_seed_kiosk(p_owner uuid, p_name text, p_city text, p_whatsapp text,
  p_owner_name text, p_trial_days int, p_note text, p_umbrellas int default 10) returns public.kiosks
language plpgsql security definer set search_path = public as $$
declare k kiosks; c1 uuid; c2 uuid; c3 uuid; i int; base text; s text; n int := 0;
begin
  base := trim(both '-' from regexp_replace(lower(translate(coalesce(p_name,''),
            'áàâãäéèêëíìîïóòôõöúùûüçñ','aaaaaeeeeiiiiooooouuuucn')), '[^a-z0-9]+', '-', 'g'));
  if char_length(base) < 3 then base := 'quiosque-' || base; end if;
  base := left(base, 30); s := base;
  while exists (select 1 from kiosks where slug = s) loop
    n := n + 1; s := left(base, 30) || '-' || substr(md5(random()::text), 1, 4);
    exit when n > 8;
  end loop;
  insert into kiosks(owner_id, name, slug, city, whatsapp, owner_name, created_by_admin, trial_ends_at)
  values (p_owner, trim(p_name), s, nullif(trim(p_city),''), nullif(trim(p_whatsapp),''), nullif(trim(p_owner_name),''),
          true, now() + make_interval(days => greatest(0, least(coalesce(p_trial_days, 7), 365))))
  returning * into k;
  if nullif(trim(p_note),'') is not null then insert into kiosk_admin_notes(kiosk_id, note) values (k.id, trim(p_note)); end if;
  insert into menu_categories(kiosk_id,name,position) values (k.id,'Bebidas',0) returning id into c1;
  insert into menu_categories(kiosk_id,name,position) values (k.id,'Porções',1) returning id into c2;
  insert into menu_categories(kiosk_id,name,position) values (k.id,'Doces',2) returning id into c3;
  insert into menu_items(kiosk_id,category_id,name,description,price,position) values
    (k.id,c1,'Cerveja lata 350 ml','Bem gelada',9,0),(k.id,c1,'Água de coco','Na própria fruta',10,1),(k.id,c1,'Refrigerante lata','Coca, Guaraná ou Fanta',7,2),(k.id,c1,'Água mineral 500 ml','Com ou sem gás',5,3),
    (k.id,c2,'Isca de peixe','Serve 2 a 3 pessoas',68,0),(k.id,c2,'Batata frita','Porção média',38,1),
    (k.id,c3,'Açaí 300 ml','Com banana e granola',22,0);
  for i in 1..greatest(1, least(coalesce(p_umbrellas,10), 50)) loop
    insert into umbrellas(kiosk_id, code, col, "row") values (k.id, i::text, (i-1) % 10, (i-1) / 10);
  end loop;
  return k;
end $$;
revoke all on function public.pv_seed_kiosk(uuid,text,text,text,text,int,text,int) from public, anon, authenticated;
grant execute on function public.pv_seed_kiosk(uuid,text,text,text,text,int,text,int) to service_role;

-- lista de clientes para o admin
create or replace function public.pv_admin_list() returns jsonb
language plpgsql stable security definer set search_path = public, auth as $$
begin
  if not pv_is_admin() then raise exception 'sem_permissao'; end if;
  return coalesce((select jsonb_agg(x order by x->>'created_at' desc) from (
    select jsonb_build_object(
      'id', k.id, 'name', k.name, 'slug', k.slug, 'city', k.city, 'whatsapp', k.whatsapp,
      'owner_name', k.owner_name, 'note', (select n.note from kiosk_admin_notes n where n.kiosk_id = k.id), 'created_at', k.created_at,
      'plan_status', k.plan_status, 'trial_ends_at', k.trial_ends_at, 'paid_until', k.paid_until,
      'billing_method', k.billing_method, 'active', pv_kiosk_active(k),
      'email', u.email, 'confirmed', u.email_confirmed_at is not null, 'last_sign_in', u.last_sign_in_at,
      'invited_at', u.invited_at,
      'umbrellas', (select count(*) from umbrellas m where m.kiosk_id = k.id),
      'orders_7d', (select count(*) from orders o where o.kiosk_id = k.id and o.created_at > now() - interval '7 days' and o.status <> 'canceled'),
      'last_order', (select max(created_at) from orders o where o.kiosk_id = k.id)
    ) x
    from kiosks k left join auth.users u on u.id = k.owner_id) s), '[]'::jsonb);
end $$;
revoke all on function public.pv_admin_list() from public, anon;
grant execute on function public.pv_admin_list() to authenticated;

-- dias grátis: p_mode 'add' soma (ou tira, com número negativo) a partir de hoje ou do fim atual; 'set' define a partir de hoje; 'end' encerra agora
create or replace function public.pv_admin_trial(p_kiosk uuid, p_days int, p_mode text default 'add') returns public.kiosks
language plpgsql security definer set search_path = public as $$
declare k kiosks; base timestamptz;
begin
  if not pv_is_admin() then raise exception 'sem_permissao'; end if;
  select * into k from kiosks where id = p_kiosk for update;
  if k.id is null then raise exception 'nao_encontrado'; end if;
  if p_mode = 'end' then
    update kiosks set trial_ends_at = now() where id = k.id returning * into k;
    return k;
  end if;
  base := case when p_mode = 'set' then now() else greatest(k.trial_ends_at, now()) end;
  update kiosks set trial_ends_at = greatest(now(), base + make_interval(days => greatest(-365, least(coalesce(p_days,0), 365)))),
                    plan_status = case when plan_status = 'canceled' then 'trial' else plan_status end
  where id = k.id returning * into k;
  return k;
end $$;
revoke all on function public.pv_admin_trial(uuid,int,text) from public, anon;
grant execute on function public.pv_admin_trial(uuid,int,text) to authenticated;

create or replace function public.pv_admin_update(p_kiosk uuid, p_name text, p_city text, p_whatsapp text, p_owner_name text, p_note text) returns public.kiosks
language plpgsql security definer set search_path = public as $$
declare k kiosks;
begin
  if not pv_is_admin() then raise exception 'sem_permissao'; end if;
  update kiosks set name = coalesce(nullif(trim(p_name),''), name), city = nullif(trim(p_city),''), whatsapp = nullif(trim(p_whatsapp),''),
                    owner_name = nullif(trim(p_owner_name),'')
  where id = p_kiosk returning * into k;
  if k.id is null then raise exception 'nao_encontrado'; end if;
  insert into kiosk_admin_notes(kiosk_id, note, updated_at) values (k.id, nullif(trim(p_note),''), now())
  on conflict (kiosk_id) do update set note = excluded.note, updated_at = now();
  return k;
end $$;
revoke all on function public.pv_admin_update(uuid,text,text,text,text,text) from public, anon;
grant execute on function public.pv_admin_update(uuid,text,text,text,text,text) to authenticated;
