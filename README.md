# Pedivem

Pedidos pelo QR Code do guarda-sol para quiosques de praia. O cliente pede pelo celular, sem instalar nada; o quiosque acompanha tudo ao vivo.

**No ar:** https://solviaoficial.github.io/pedivem/

| Caminho | O que é |
|---|---|
| `/` | Site de vendas (landing) com cadastro de interessados |
| `/app/` | Painel do quiosque: mapa 3D, fila, cozinha, histórico, relatórios, cardápio, guarda-sóis e QR, equipe, assinatura. Instalável como app (PWA) |
| `/p/?g=<token>` | Site do cliente, aberto pelo QR Code de cada guarda-sol |
| `supabase/migrations/` | Banco (Postgres + RLS), em ordem: 001 a 006 |
| `supabase/functions/asaas` | Cobrança da assinatura no Asaas (Pix R$ 95 / cartão R$ 110) + webhook |
| `pos-app/` | App Android do Pedivem para maquininha (Moderninha Smart do PagBank e POS Android da Stone): abre o painel e cobra na própria máquina. O GitHub Actions gera os APKs em Releases › `pos-latest` |
| `supabase/functions/ai-menu` | IA que monta o cardápio a partir de foto, PDF, texto, ditado ou link (qualquer provedor) |

## Segredos (Supabase → Edge Functions → Secrets)

- `ASAAS_API_KEY`: chave do Asaas (sandbox `$aact_hmlg_…` ou produção `$aact_prod_…`).
- `AI_API_KEY` (+ opcionais `AI_PROVIDER`, `AI_MODEL`, `AI_BASE_URL`, `AI_VISION_*`, `AI_DAILY_LIMIT`).

Nenhuma chave secreta fica neste repositório. A chave `sb_publishable_…` usada nas páginas é pública por natureza e protegida pelas regras de acesso (RLS) do banco.

## Publicação

GitHub Pages, branch `main`, pasta raiz. As páginas são HTML estático; as bibliotecas vêm de cdnjs/jsdelivr.
