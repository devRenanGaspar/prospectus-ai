# Prospectus — revisão geral de produção (2026-12-09)

Checagem feita contra produção (projeto Supabase `tumqhovjzjojmrfoshou`,
`prospectus.ia.br`), não contra o repositório. Só leitura: nada foi alterado.

## Veredito

O sistema **está de pé e em uso**. Site, banco, edge functions, n8n, WhatsApp,
cobrança e e-mail de signup todos respondendo. O que trava um usuário novo não é
indisponibilidade — é que **o provisionamento de um tenant novo é manual**.

## O que está comprovadamente funcionando

| Camada | Evidência |
|---|---|
| Frontend | `GET https://prospectus.ia.br/` → 200 em 0,4 s; bundle servido (`index-qWv69yEU.js`) é um build desta árvore |
| Supabase | projeto ACTIVE_HEALTHY, Postgres 15 |
| Edge functions (24 h) | `n8n-proxy` 1.461× 200, `send-queue-poll` 96× 200 (= 1 a cada 15 min, como esperado), `webhook-proxy` 200 |
| n8n | `n8n.action_completed` 5.743 eventos em 7 dias, último 2026-12-09 10:17 — zero eventos `failed` em 7 dias |
| WhatsApp | `whatsapp_connection_events` 22 em 30 dias, último 2026-12-07 |
| Conversa | últimas mensagens 2026-12-08 00:47 (LEAD 6.612 / AI 5.302 / USER 1.019 no total) |
| Cobrança | todas as 4 ações cobrando: GENERATE_COPY, SEND_MESSAGE, FIND_LEAD e **AI_CONVERSATION_TURN** (última 2026-12-08) |
| Signup + e-mail | 5 signups desde 2026-11-03, todos com `email_send_log.status='sent'` (último 2026-12-07) |
| Filas | `ops_stuck_copy_requests` 0, `ops_stuck_searches` 0, `ops_orphan_charges` sem nada novo desde março |
| Código | 202 testes unitários passando (21 arquivos) |
| Migrations | repo e prod em sincronia, exceto um carimbo (ver item 6) |
| Segurança | advisors sem nada explorável; `admin_add_credits` e `admin_apply_subscription_credits` são `service_role` apenas |

Uso real está baixo, não quebrado: 7 buscas em 30 dias, nenhum lead novo em 7
dias, 310 leads em 30 dias. `FIND_LEAD` cobra normalmente e nenhuma busca está
travada — é falta de tráfego, não falha.

## Problemas encontrados, por impacto em usuário novo

### 1. Provisionamento de tenant é manual (bloqueia usuário novo)
Os workflows do agente leem e escrevem estado por tenant em
`crm_<whatsapp_number>` (e memória em `n8n_<whatsapp_number>`). **Não existe
nenhuma função/trigger no banco que crie essas tabelas.** As 57 que existem
vieram de uma migration de uma vez só (`20260814213355_seed_per_tenant_crm_tables_before_n8n_cutover`),
que percorre os profiles existentes. Quem cadastra depois só tem tabela se
alguém criar à mão.

Hoje há **5 usuários com número de WhatsApp e crédito, mas sem tabela `crm_`**:

Os números em si não entram aqui nem no repo: são dados de cliente, e este
repo já foi publicado como snapshot. Para ver quem são, consulte a view
`ops_missing_tenant_tables` em produção.

| Conta | Número | Criado | Créditos | Leads |
|---|---|---|---|---|
| A | normalizado | 2026-09-28 | 87 | 18 |
| B | normalizado | 2026-09-24 | 100 | 30 |
| C | sem DDI, com espaço | 2026-06-08 | 92 | 2 |
| D | tab e `+` na frente | 2026-06-06 | 100 | 0 |
| E | normalizado | 2026-05-19 | 51 | 20 |

Consequência documentada na própria migration: sem a tabela, o nó de fallback do
n8n cria uma **vazia**, e lead sem linha `agent_on_off` é tratado como *ligado* —
o agente volta a mandar mensagem para lead que o operador desligou.

**Correção:** uma função `provision_tenant_tables(user_id)` chamada no momento em
que o profile salva o `whatsapp_number`, com o mesmo schema do fallback do n8n.
Enquanto isso não existe, rodar o bloco da migration de 2026-08-14 a cada
cadastro novo (ele é `create table if not exists` + insert com `not exists`, então
é seguro repetir).

### 2. Número de WhatsApp sem normalização (bloqueia usuário novo)
Duas das contas acima (C e D) têm número impossível de virar identificador:
uma sem DDI e com espaço no meio, outra com tab e `+` na frente. Essas nunca
terão tabela, nem com o item 1 resolvido. Falta validar/normalizar para dígitos
no salvamento do perfil (e corrigir os registros existentes).

### 3. Três leads pagos e nunca enviados, em laço infinito
`status='SEND_PENDING'`, `ai_generated_copy` **nulo**, e **cobrados**
(`SEND_MESSAGE` em `usage_logs`, 1 cobrança cada):

- `3e76150f…` e `010c7887…` — usuário `431e2978…`, parados desde 2026-10-09
- `0579baaf…` — usuário `a0b8d8b2…`, parado desde 2026-12-02

Sem copy, o n8n não tem o que enviar e nunca reporta de volta; a lease de 10 min
expira e `get_send_queue_batch()` reclama o mesmo lead a cada ciclo — o
`send_claimed_at` deles é reescrito a cada 15 minutos, indefinidamente. O
usuário `431e2978…` **não tem nenhum envio desde 2026-10-09** e esses dois leads
são tudo o que ele tem na fila.

Duas coisas para corrigir: (a) os 3 leads (voltar para `COPY_READY`/`NEW` e
estornar, ou gerar copy), e (b) a causa — `request_send` deveria recusar lead sem
copy, e o poll deveria desistir de um lead depois de N reclamações em vez de
girar para sempre.

### 4. 107 leads travados em COPY_PENDING desde setembro, sem estorno
Todos de um único incidente (2026-09-09 23:51 → 2026-09-10 11:32), todos sem
copy. Os `copy_requests` correspondentes já saíram do radar
(`ops_stuck_copy_requests` = 0), mas os leads ficaram parados e o
`GENERATE_COPY_REFUND` não é usado desde 2026-08-14 — ou seja, foi cobrado e não
entregue. Existe migration de precedente para isso
(`20260814184634_refund_stuck_copy_requests`).

### 5. Tabela `subscriptions` abandonada
62 linhas com `status='active'` e **todas** com `current_period_end` no passado
(a mais recente venceu 2026-09-02); nenhum `subscription_events` desde
2026-08-03. Hoje o acesso é governado por `credits_balance` + `role`, e
`subscriptions` só aparece em tela (`Settings`, `AdminUsers`), então isso não
bloqueia ninguém — mas qualquer regra nova que confiar nessa tabela vai ler
informação errada. Decidir: automatizar a renovação ou parar de mostrar.

### 6. Itens menores
- `frontend-telemetry`: 10 de 15 chamadas em 24 h voltam **403 ORIGIN_NOT_ALLOWED**.
  O header `Origin` não é gravado nos logs, então a origem não foi identificada —
  parte da telemetria (`frontend.web_vital`, `frontend.navigation`) chega, o
  resto é descartado. Observabilidade incompleta, sem impacto no usuário.
- ~~Migrations fora de passo em um carimbo~~ **corrigido em 2026-12-10:** o repo
  tinha `20260823170000_add_industria_niche.sql` e prod havia registrado a mesma
  mudança como `20260824103050`. O arquivo local foi renomeado para o carimbo que
  prod registrou (conteúdo idêntico, já aplicado), porque o `supabase db push`
  recusa rodar enquanto houver versão remota sem arquivo local.
- Supabase Auth com **proteção de senha vazada desativada** (HaveIBeenPwned).
  Um clique no painel.
- `vault.decrypted_secrets` ainda não tem `email_queue_service_role_key`
  (resíduo da importação do Lovable). Não está causando dano: os e-mails de
  signup saem por outro caminho e estão todos `sent`.

## Checado e descartado

- **`ops_double_sends` (81 leads em 30 dias, 203 no total) não é bug.** Amostrei
  o lead `0f205525…`: primeira abordagem 2026-11-17, segunda 2026-12-07 com copy
  que diz "Aqui é a Marina **de novo**". É reabordagem intencional, cobrada por
  envio, como deveria. A view só sinaliza "mais de uma cobrança de envio no
  mesmo lead", o que é esperado nesse fluxo.
- **AI_CONVERSATION_TURN não está com vazamento de receita.** 577 cobranças,
  última 2026-12-08 00:47.
- **E-mail transacional não está quebrado.** As linhas `pending` no
  `email_send_log` são o primeiro estado de cada envio, não falha: todo signup
  tem o par `pending` → `sent`.

## Ordem sugerida

1. Itens 1 + 2 juntos (provisionamento + normalização do número) — é o que libera
   usuário novo e o que evita o agente mandar mensagem para lead desligado.
2. Item 3 (destravar os 3 leads e fechar a causa no `request_send`/poll).
3. Item 4 (estornar/limpar os 107 de setembro).
4. Itens 5 e 6.
