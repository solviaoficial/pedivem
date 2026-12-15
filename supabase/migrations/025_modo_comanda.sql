-- Modo de pedido do quiosque:
--   qr      = o cliente pede pelo QR Code do guarda-sol (padrão)
--   comanda = o garçom anota tudo no sistema (sem QR); conta única sem nome ou contas com nome
begin;
alter table public.kiosks add column if not exists order_mode text not null default 'qr';
alter table public.kiosks drop constraint if exists kiosks_order_mode_chk;
alter table public.kiosks add constraint kiosks_order_mode_chk check (order_mode in ('qr','comanda'));
grant update (order_mode) on public.kiosks to authenticated;
commit;
