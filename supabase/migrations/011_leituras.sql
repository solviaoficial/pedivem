-- Índices das leituras do painel e de pv_state. Sem alterações de dados, funções ou RLS.
-- Aplicar fora do horário de pico. Em tabelas grandes, criar previamente cada
-- índice com CREATE INDEX CONCURRENTLY em comandos separados, fora de transação.
begin;
set local lock_timeout = '2s';
set local statement_timeout = '30s';

-- A conta do cliente consulta os itens de cada pessoa, inclusive os já entregues.
create index if not exists order_items_guest_idx on public.order_items (guest_id);
create index if not exists orders_tab_created_idx on public.orders (tab_id, created_at);
create index if not exists messages_tab_created_idx on public.messages (tab_id, created_at);
create index if not exists messages_guest_created_idx on public.messages (guest_id, created_at);
create index if not exists requests_tab_created_idx on public.requests (tab_id, created_at);

-- A fila só precisa das solicitações e comandas abertas no quiosque.
create index if not exists requests_open_kiosk_idx on public.requests (kiosk_id) where status = 'open';
create index if not exists tabs_open_kiosk_idx on public.tabs (kiosk_id) where status = 'open';

-- Ordenação usada pelo editor e pela leitura do cardápio.
create index if not exists menu_categories_kiosk_pos_idx on public.menu_categories (kiosk_id, position);
create index if not exists menu_items_kiosk_pos_idx on public.menu_items (kiosk_id, position);
create index if not exists menu_items_available_category_idx on public.menu_items (category_id, position) where available;
commit;
