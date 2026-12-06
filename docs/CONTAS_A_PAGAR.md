# Contas a Pagar — controle de pagamentos (a partir de 01/12/2026)

Decisões de 06/12/2026: a partir de 01/12/2026 as despesas da **Agibens** são lançadas, pagas e
(futuramente) conciliadas no sistema. A planilha *2026_Fluxo_de_Caixa_-_v10* deixa de ser a fonte do
Contas a Pagar a partir dessa data. Ela continua alimentando **Contas a Receber e saldos**, que não mudam.
A DRE segue em **regime de caixa**.

## Como funciona

| Item | Regra |
|---|---|
| Quem opera | Só **Administrador** (`is_admin()`): lançar, editar, pagar, estornar e cancelar. Os demais perfis apenas consultam. |
| Título do novo controle | `titulos_pagar.controle_pagamentos = true`. Status, valor pago, data de pagamento, juros, multa e desconto são **derivados** de `pagar_pagamentos` e não podem ser editados diretamente (trigger `titulo_pagar_protege`). |
| Status | `Em aberto` → `Parcialmente pago` → `Pago`; ou `Cancelado`. "Vencido" é calculado na tela (vencimento < hoje e saldo > 0). |
| Pagamento | Um título pode ter vários pagamentos (parciais). `valor_principal` é a parte da despesa quitada (inclui o desconto obtido). `valor_total` = principal + juros + multa − desconto = saída de caixa. |
| Correção | Pagamento nunca é apagado: correção por **estorno** com motivo. Título nunca é apagado: **cancelamento** com motivo, só sem pagamentos ativos e fora de borderô. |
| Duplicidade | Mesmo fornecedor + vencimento + valor gera aviso, e o lançamento só segue com confirmação. Pagamento repetido (duplo clique, rede) é bloqueado pela chave de idempotência. |
| NF | "Aguardando NF" ou documento "Pendente" **pode ser pago**, mas fica sinalizado (alerta na lista, no detalhe e na baixa). |
| Recorrência | Na criação, o formulário pergunta se a despesa se repete (semanal, quinzenal, mensal, anual ou a cada N dias; até 120 lançamentos, por quantidade ou data final). Na edição de uma parcela, é possível aplicar a mudança "só nesta" ou "nesta e nas seguintes ainda não pagas". |
| Fornecedores | Cadastro `fornecedores` (único por nome normalizado), com CPF/CNPJ, PIX e dados bancários. É visível só ao administrador. |
| Departamento | Setor de origem da despesa (`departamentos`). Pode ser criado no próprio formulário. |
| Auditoria | `auditoria` grava o antes e o depois de títulos do controle, pagamentos, fornecedores e departamentos. O detalhe do título mostra o histórico. |

### DRE e Fluxo de Caixa (regime de caixa)
Para cada pagamento não estornado, no mês da data de pagamento:
- principal − desconto vai para a categoria do título;
- juros vão para **3.4.03 Juros Passivos**;
- multa vai para **3.4.04**.

O previsto continua sendo o valor do título no mês do vencimento. O "em aberto" do mês corrente usa o **saldo**, ou seja, o parcialmente pago conta só pelo que falta.
Empréstimos: principal em **4.2.02** (patrimonial, fora da DRE); juros em **3.4.08**.

### Borderô
Ao confirmar no borderô o pagamento de um título do novo controle, é registrado um pagamento
(`pagar_registrar_pagamento`, com `bordero_item_id` e a conta do borderô). O valor não pode passar do
saldo. Juros e multa são lançados pela tela de Contas a Pagar. Títulos parcialmente pagos podem entrar em borderô.

## Banco de dados (migrations em `supabase/migrations`)

| Arquivo | Conteúdo |
|---|---|
| `20261206_00_seguranca_backups_logs.sql` | Backups `bkp_*` movidos para o schema `backup` (sem acesso pela API). Funções de trigger do borderô deixam de ser chamáveis. `logs` passa a não aceitar edição. |
| `20261206_01_pagar_estrutura.sql` | Tabelas `fornecedores`, `departamentos`, `pagar_series`, `feriados`, `pagar_pagamentos` e `auditoria`. Novas colunas em `titulos_pagar`. Triggers de auditoria. |
| `20261206_02_pagar_regras_funcoes.sql` | Escrita em `titulos_pagar` só para admin. Proteção dos campos derivados. Funções `pagar_salvar`, `pagar_registrar_pagamento`, `pagar_estornar_pagamento`, `pagar_cancelar` e `pagar_recalcular`. |
| `20261206_03_sync_fluxo_v10_corte.sql` | `sync_fluxo_v10` só mexe no Contas a Pagar legado com vencimento **antes de 01/12/2026**. Receber e saldos não mudam. |
| `20261206_04_carga_agenda_planilha_v10.sql` | Carga da Agenda de Pagamentos com vencimento ≥ 01/12/2026: 109 títulos, R$ 370.255,85. 21 vieram marcados como pagos (R$ 49.260,87). As 84 linhas espelho antigas da sincronização foram copiadas para `backup.titulos_pagar_sync_espelho_20261206` e removidas. |

Todas as funções de escrita conferem a permissão no banco. A tela só esconde botões, o que não é segurança.

## Pendências e limitações conhecidas
- **Publicação**: o front-end está na branch `claude/contas-a-pagar-controle`. O push foi recusado porque o app do Claude no GitHub não está instalado na organização *nexagestao*.
- **21 pagamentos da carga**: a planilha não informa a data real nem a conta. Foram gravados com **data = vencimento** e **sem conta bancária**, com observação "conferir". Ajuste: estorne e registre de novo com a data e a conta corretas.
- **3 títulos sem fornecedor** na planilha (linhas 75–77, Indenização de R$ 16.600 cada) foram gravados como "(SEM FORNECEDOR NA PLANILHA)".
- **Placas como fornecedor**: linhas cujo fornecedor na planilha é só a placa (ex.: QBP4C45) mantêm a placa como fornecedor.
- **Possível duplicidade com a base antiga**: 2 títulos legados (CAP-166 ITAU Tarifas R$ 143,47, venc. 01/12, e CAP-170 CLARO R$ 107,48, venc. 05/12, ambos "Pago") coincidem com as linhas 36 e 38 da Agenda importada. Eles não foram alterados (fora do escopo da carga) e precisam ser conferidos.
- **Ainda não feito**: conciliação OFX, geração automática de títulos a partir de Dívidas, calendário de feriados (tabela criada, sem dados) e fluxo diário. Pendentes por decisão: Reserva, Jornada/Sinistro e aba Desconto.
- **Parcial em outras telas**: a previsão diária de caixa já usa o saldo; listas do report diário e do dashboard ainda mostram o valor cheio do título parcialmente pago.
- **Segurança (painel Supabase)**: ativar *Leaked password protection* em Authentication › Settings.
