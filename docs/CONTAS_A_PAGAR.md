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
| Despesa paga | Vencimento e valor previsto ficam **travados** (no banco e na tela). Os dados cadastrais (descrição, fornecedor, categoria, departamento, placa, cooperativa, documentação, observação) continuam editáveis, inclusive de meses anteriores. |
| Correção | Pagamento nunca é apagado: correção por **estorno** com motivo. Título nunca é apagado: **cancelamento** com motivo, só sem pagamentos ativos e fora de borderô. |
| Duplicidade | Mesmo fornecedor + vencimento + valor gera aviso, e o lançamento só segue com confirmação. Pagamento repetido (duplo clique, rede) é bloqueado pela chave de idempotência. |
| NF | "Aguardando NF" ou documento "Pendente" **pode ser pago**, mas fica sinalizado (alerta na lista, no detalhe e na baixa). |
| Recorrência | Na criação, o formulário pergunta se a despesa se repete (semanal, quinzenal, mensal, anual ou a cada N dias; até 120 lançamentos, por quantidade ou data final). Ao **salvar** a edição de uma parcela que tem próximas parcelas em aberto, o sistema pergunta: "Só nesta" ou "Nesta e nas próximas". Nas próximas, o vencimento anda o mesmo número de dias, e NF, documento e anexo de cada uma não mudam. Despesas vindas da planilha não formam série e por isso não perguntam. |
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

## Conta de pagamento, boleto e dados do fornecedor
- **Conta de pagamento** no cadastro da despesa (`titulos_pagar.conta_bancaria_id`): de onde sai o dinheiro. Vem marcada na baixa e, com isso, o pagamento já entra na conta certa para a conciliação. Em despesas repetidas, ao alterar "esta e as próximas", a conta vale para todas. A lista do Contas a Pagar tem filtro por conta (inclusive "Sem conta definida").
- **Linha digitável / código de barras** do boleto (`titulos_pagar.linha_digitavel`), só no título em que foi informada.
- **Fornecedor › Recebe por** (`fornecedores.recebe_por`): PIX exige a chave; Transferência exige banco, agência e conta; **Boleto não exige dados bancários**. Ao escolher um fornecedor que recebe por boleto, a forma de pagamento vem como Boleto.
- **Cadastrado na Hinova** (`fornecedores.hinova_cadastrado`): na baixa, se a conta for Hinova e a forma for PIX com um fornecedor que não está marcado, aparece um aviso.
- **Copiar dados:** no detalhe da despesa em aberto (e recolhido na baixa) há o bloco "Dados para pagamento". Cada campo tem um botão de copiar: favorecido, CPF/CNPJ, chave PIX, banco, agência, conta, linha digitável, valor, vencimento, NF e descrição. Há também o botão "Copiar tudo".

- **Pedido de cadastro do favorecido (Hinova Pay)**: botão "Copiar pedido de cadastro" nos Dados para pagamento (quando o fornecedor não está marcado como cadastrado na Hinova) e nos Dados do fornecedor. Copia a mensagem pronta para o WhatsApp: `*CADASTRAR FAVORECIDO*`, favorecido e, para PIX, a chave com o rótulo pelo tipo (PIX CNPJ, PIX CPF, PIX Celular, PIX E-mail ou Chave PIX); para Transferência, CPF/CNPJ, banco, agência e conta. Se faltar algum dado, avisa o que falta e não copia. Fornecedor por boleto não tem o botão.

## Lançamentos antigos, filtros e ordenação
- **Lançamentos antigos** (antes do controle de pagamentos, como os importados do MGF): o detalhe mostra os dados e o botão **Editar dados**.
  - Podem ser corrigidos: fornecedor, descrição, categoria, departamento, NF, placa, cooperativa, voluntário, associado, responsável, link e observação.
  - Datas, valores e situação não mudam. O banco recusa a mudança mesmo que alguém tente.
  - Cada edição fica no histórico, com o antes e o depois (`pagar_editar_antigo`).
- **Mais filtros**:
  - por lista: categoria (inclui "Sem categoria"), departamento, cooperativa (inclui rateio), etapa, documento fiscal, conta de pagamento e origem (lançadas no sistema ou antigas);
  - por texto, aceitando parte do valor: placa, nota fiscal e responsável;
  - o botão mostra quantos filtros estão ativos, e **Limpar filtros** zera tudo, inclusive a busca e as datas.
- **Ordenação**:
  - clique no título da coluna (Vencimento/Pagamento, Fornecedor, Documento, Categoria, Centro, Valor ou Status); clicar de novo inverte a ordem;
  - na data, crescente é do mais antigo para o mais recente;
  - "voltar ao padrão" restaura a lista agrupada por período.

## Importar relatório MGF: receitas recebidas
- O mesmo arquivo do MGF traz as despesas pagas e as receitas recebidas ("PAGA" + "CONTAS A RECEBER").
- A prévia mostra cada parte separada, com uma caixa para marcar o que importar. Se as despesas do período já foram importadas, essa caixa vem desmarcada, para não perder as correções feitas nelas.
- As receitas entram no Contas a Receber como "Recebido", com a data e o valor do recebimento. A DRE dos meses antes de 01/12 passa a mostrar a receita real.
- O que havia no período é cancelado com motivo (cópia em `backup.bkp_titulos_receber_mgf`): previsões e baixas antigas da planilha. Uma importação MGF anterior do mesmo período é substituída.
- Transferências entre contas, aplicações e resgates ficam fora.
- A categoria é escolhida pelo nome da descrição: FECHAMENTO → 1.1.01, ADESÃO → 1.1.02, RENDIMENTO DE APLICAÇÕES → 1.2.01, mais as que têm o mesmo nome no plano de contas. As demais aparecem na prévia como "sem categoria".
- A DRE deixou de somar lançamentos cancelados no previsto.

## Importar relatório MGF (meses anteriores a 01/12/2026)
Botão **Importar relatório MGF** no Contas a Pagar (só administrador). Carrega as despesas **pagas** do relatório "MGF - Relatório / Resultado" da Hinova:
- **Leitura**:
  - lê todas as abas e junta os blocos exportados em datas diferentes; uma linha repetida entre blocos conta uma vez;
  - usa a coluna "Data vencimento", e não a "original";
  - quando o Excel transformou o valor pago em data (16.11 → 16/nov), vale o valor da parcela.
- **Período**:
  - você escolhe o início e o fim, sempre antes de 01/12/2026;
  - tudo o que havia no período é **substituído**: lançamentos antigos e programações em aberto ficam **cancelados com motivo**, e uma importação MGF anterior do mesmo período é trocada pela nova;
  - antes de qualquer mudança, uma cópia vai para `backup.bkp_titulos_pagar_mgf`;
  - despesas do controle de pagamentos nunca são tocadas.
- **Fora da DRE**: transferências entre contas, aplicações e resgates.
- **Categoria**: pelo nome da descrição (plano de contas e apelidos aprovados, como Sindicância → 2.1.05, Ajuda profissional → 3.1.04 e Brindes e eventos comerciais → 3.1.03). O que não casa entra sem categoria e aparece na prévia.
- Sempre há **prévia** com totais por mês antes de gravar (`pagar_importar_mgf`, `p_simular`).

## Cadastro em janela e histórico por campo
- **Janela central**: o cadastro e a edição abrem numa janela no centro da tela, com seções recolhíveis (Dados, Classificação, Operacional, Pagamento, Recorrência, Documentação e Observações), atalhos para cada seção e os botões Cancelar e Salvar sempre visíveis. Os campos e as regras são os mesmos de antes. Ao salvar, todas as seções se abrem, para que nenhum aviso fique escondido.
- **Histórico** (no detalhe, "Ver alterações"): uma linha por campo alterado, com data, usuário, campo, valor anterior (riscado) e valor novo. Os valores aparecem formatados (moeda, data, nome do departamento, da conta e da categoria). Mostra também a criação da despesa e cada pagamento. Lê a tabela `auditoria`, por isso só o administrador vê.

## Resumo da repetição e parcelas
No detalhe de qualquer parcela de uma repetição aparece o bloco **Repetição · parcela N de M**:
- **totais**: previsto, pago e em aberto; e as quantidades de parcelas pagas, pendentes e vencidas;
- **lista de todas as parcelas** (número, vencimento, valor e situação), com filtro Todas / Pagas / Pendentes / Vencidas / Parciais e busca por número ou vencimento. Clicar numa parcela abre o detalhe dela, e o resumo e o filtro continuam lá.
- **Ao salvar a edição**, você escolhe o alcance: **só nesta**, **nesta e nas próximas** (não pagas) ou **toda a série**. Toda a série inclui as parcelas anteriores e as próximas não pagas, e pede uma confirmação que mostra a lista das parcelas afetadas. Parcelas pagas, parciais ou canceladas nunca mudam em lote (`pagar_salvar`, escopo `serie`).

## Criar repetição a partir de um lançamento solto
No detalhe de uma despesa sem repetição aparece o botão **"Criar repetição"** (função `pagar_criar_serie`).
- Você escolhe a periodicidade e a quantidade (ou a data final). O lançamento vira a parcela 1.
- **Prévia** antes de gravar: para cada data seguinte, um lançamento solto do mesmo fornecedor a até 10 dias é **aproveitado** (vinculado à série, mantendo valor, vencimento, NF e pagamentos dele). Os que faltarem são **criados** copiando os dados do original: categoria, departamento, conta, placa, cooperativa, rateio etc.
- Na prévia dá para desmarcar um aproveitamento. Nesse caso, aquele lançamento fica solto e a parcela daquela data é criada.
- Depois disso, editar qualquer parcela pergunta se a alteração vale também para as próximas.

## Cooperativa, voluntário, associado e rateio
- **Cadastros** (botão "Cooperativas e voluntários" no Contas a Pagar): tabelas `cooperativas` e `voluntarios`. Dá para colar uma lista inteira, um nome por linha; para voluntários, `Nome ; Cooperativa`. Itens podem ser inativados. Quando há cooperativas cadastradas, a despesa só aceita cooperativa do cadastro.
- **Campos obrigatórios por categoria** (`pagar_campos_faltando`, mesma regra no front):
  - 2.1 Sinistro, 2.2 Assistência e 2.3 Rastreador: placa, cooperativa, voluntário e associado;
  - 3.3.6 Viagens: cooperativa;
  - contas coletivas (2.1.07 Seguro RC/D&O, 2.3.01 Mensalidade de rastreamento e 2.3.04 Central de monitoramento): só cooperativa (ou rateio).
  - Despesa rateada entre cooperativas dispensa placa, voluntário e associado.
- **Pendências:** despesas já lançadas sem esses dados ganham a marca "Dados" na lista, um aviso com o filtro "Ver só essas" e um alerta no detalhe. A baixa não é bloqueada.
- **Rateio** (`titulos_pagar.rateio` = `[{cooperativa, pct}]`, soma 100%): a despesa é paga cheia uma vez só. Os nomes também vão para `cooperativa_rateio`. A "Performance Comercial" usa o percentual de cada uma (antes dividia igual). Na tela há os botões "Dividir igualmente" e "Todas as ativas", e cada linha pode ser preenchida por % ou por valor.
- **Rateio por placa** (NF com várias placas, ex.: guincho de 4 placas): no mesmo "Ratear o valor", escolha "Por placa". Cada linha tem placa e valor; cooperativa, associado e voluntário vêm da base de placas (busca exata). Placa fora da base (terceiro) aparece marcada e a cooperativa é escolhida à mão. Fica em `titulos_pagar.rateio` = `[{placa, cooperativa, associado, voluntario, valor, pct}]`; `cooperativa_rateio` guarda as cooperativas distintas (com uma só, ela vai também em `cooperativa`). Regras no banco: pelo menos duas placas, placa sem repetir, cooperativa em toda linha (pode repetir entre placas), valor > 0 e soma das placas = valor da despesa. A "Performance Comercial" soma as placas de cada cooperativa. As placas aparecem na lista e na busca/filtro de placa. Lançamentos antigos (MGF/planilha) não têm rateio.
- **Rateio por categoria** (uma conta dividida entre várias categorias do plano): na tela, "Ratear entre categorias" logo abaixo da categoria. Cada linha tem categoria e valor; a soma fecha com o valor da conta. Fica em `titulos_pagar.rateio_categorias` = `[{conta, valor, pct}]` (migração 31); `conta_codigo` guarda a parte de maior valor. Regras no banco: pelo menos duas categorias, sem repetir, valor > 0, soma = valor da despesa; os campos obrigatórios valem para todas as categorias do rateio. A DRE (previsto e pago), o detalhe da DRE e a Performance Comercial distribuem o valor pelas partes; o filtro por categoria acha a conta por qualquer uma delas. Independe do rateio por cooperativa/placa. Edição em lote que troca a categoria desfaz o rateio por categoria.
- **Seletor de categoria**: em todas as telas, só o nome da categoria (sem o código), agrupado pelo grupo do plano, com busca por nome, grupo ou observação (sem acento). O código continua sendo o valor guardado.
- **Departamento:** o antigo "Centro (legado)" da planilha virou departamento (migration 09). No detalhe aparece um campo só.

## Base de placas (relatório do SGA)
- Tabela `placas`: placa (só letras e números, maiúsculas), matrícula, associado, voluntário, cooperativa e `ativa`. Só o administrador lê, porque há dados pessoais. A escrita é feita só pela função `placas_importar`.
- **Importar ou atualizar:** em Contas a Pagar › "Cooperativas, voluntários e placas" › aba **Placas**, escolha o relatório do SGA (.xls, que é uma tabela HTML, .xlsx ou .csv) com as colunas Nome, Matrícula Associado, Placa, Voluntário e Cooperativa.
  - Sempre aparece uma **prévia** antes de gravar: novas, alteradas, iguais, ausentes, veículos 0km, sem placa e sem nome, repetidas com dados diferentes e fora do padrão.
  - Opção de inativar as placas que não vieram no relatório.
  - Cooperativas e voluntários novos entram no cadastro com a grafia do SGA (sem espaço duplo). O voluntário fica ligado à cooperativa em que mais aparece.
  - Cada importação fica registrada em `importacoes` (abas = "Base de placas (SGA)"). Alterações e inativações ficam na `auditoria`.
- **Na despesa:** ao digitar a placa, a busca é **exata** e preenche associado, voluntário e cooperativa.
  - Placa fora da base → aviso, e os campos ficam como estão.
  - Placa inativa → aviso, e só preenche se você clicar em "Usar mesmo assim".
  - Ao abrir uma despesa já salva, a tela mostra se os dados conferem com a base ou estão diferentes (com o botão "Usar os dados da base").
  - Tudo pode ser corrigido à mão, e a alteração fica no histórico da despesa.
- **Veículo 0km (ainda sem placa):** os dados vêm pelo **nome do associado** (migration 29).
  - Na importação, as linhas do SGA sem placa e com nome entram como veículo 0km (`placas.placa` vazia, uma por associado + matrícula). Só ficam de fora as linhas sem placa e sem nome. "0KM" escrito na coluna Placa também conta como 0km.
  - Na despesa, marque "Veículo 0km": a placa fica gravada como `0KM` e vale como placa preenchida nas categorias 2.1, 2.2 e 2.3. O campo Associado sugere nomes da base; ao escolher, cooperativa e voluntário são preenchidos. Busca exata pelo nome (sem acento, maiúsculas, espaço simples), em todos os veículos do associado, com e sem placa.
  - Se o associado tiver cooperativa ou voluntário diferentes entre os veículos, a tela mostra as opções para escolher.
  - Com placa preenchida (e na base), quem manda é a placa.
  - Rateio por placa: a linha aceita placa vazia (ou `0KM`) com o associado. Linhas 0KM não podem repetir o associado.
- **Recuperação de sinistro (receita):** na conciliação do extrato, uma entrada pode ir para 2.1.06/2.1.99 (abate o custo de Sinistro na DRE). A linha pede placa e associado: a placa da base preenche cooperativa, associado e voluntário; sem placa, use 0KM e o associado. Sem placa, a linha não é conciliada.
- Placa repetida no arquivo com dados diferentes **não entra**: o sistema não escolhe sozinho.

## Documentos do Drive (só banco, tela ainda não feita)
Tabela `pagar_documentos_drive` e funções `drive_sync` (com chave), `drive_vincular`, `drive_desvincular` e `drive_ignorar`.
- O nome do arquivo (`AAAA-MM-DD_Fornecedor_Valor_...`) é lido e o arquivo é ligado à despesa quando só há um candidato. NF e recibo preenchem o anexo e a NF da despesa; o comprovante vai para o pagamento.
- Carga de dez/2026 feita: 42 arquivos, 25 vinculados e 17 pendentes.

## Conciliação bancária (etapa 1)
Tela **Financeiro › Conciliação Bancária**, que só o administrador vê e só funciona para a Agibens.
- **Sem depender de OFX** (aba "Pagamentos do CAP", a que abre por padrão): cada pagamento do Contas a Pagar aparece como *A conciliar*, *Conciliado* (marcado à mão) ou *Conciliado (extrato)*. Na baixa, a opção "Já conferi no banco" vem marcada e concilia na hora. Na tela, dá para conciliar um a um (informando conta e data, se faltarem) ou vários de uma vez, e também desfazer. Função `conc_marcar_pagamento`; colunas `pagar_pagamentos.conciliado_manual*`.
- **Importar extrato (OFX):** o arquivo é lido no navegador e só os lançamentos são enviados a `conc_importar`. Lançamentos antes de 01/08/2026 são ignorados (corte da etapa 2). Uma linha repetida não entra de novo (chave = FITID + data + valor). Na 1ª importação, o número da conta que vem no OFX fica guardado (`contas_bancarias.ofx_acctid`): nas seguintes, a conta é reconhecida sozinha, e um arquivo de outra conta gera aviso.
- **Casamento automático** (`conc_casar_auto`): saída do extrato ↔ pagamento ainda não conciliado com o mesmo valor total. Vale para pagamento na mesma conta (até ±3 dias) ou sem conta (até ±5 dias). Só vincula quando o par é único dos dois lados.
- **Ao conciliar**, a data e a conta do pagamento passam a ser as do banco (regime de caixa). A observação guarda a data anterior e a auditoria guarda o antes e o depois. É assim que os 21 pagamentos da carga (data estimada, sem conta) ficam corretos.
- **Manual:** marcar um ou mais pagamentos cuja soma feche com a saída (`conc_vincular`). Ou **"Baixar e conciliar"** uma despesa em aberto: registra o pagamento com a data, a conta e o valor do banco (`conc_baixar_titulo`).
- **Sem vínculo:** transferência, tarifa, aplicação etc. (`conc_ignorar` com motivo). Entradas são só marcadas como conferidas, porque o Contas a Receber segue na planilha.
- **Desfazer** (`conc_desvincular`): a linha volta para pendente e os pagamentos continuam registrados.
- **Próximas etapas:**
  - lançar tarifas e outras saídas direto do extrato;
  - transferências entre contas reconhecidas sozinhas;
  - regras aprendidas por histórico;
  - resumo do mês;
  - ligação com os documentos do Drive.

## Conciliação bancária (etapa 2: desde 01/08/2026)
- **Extratos aceitos**: OFX, **PDF do Itaú**, **PDF do Asaas** e **Excel da Hinova Pay**. O arquivo é lido no navegador (o leitor de PDF, pdf.js 3.11.174, é baixado do CDN jsdelivr só quando um PDF é escolhido). A prévia mostra período, saldo inicial, movimento e saldo final. **A importação só é liberada quando saldo inicial + movimento = saldo final**, e o banco confere de novo (`conc_importar` recusa o arquivo que não fecha).
- **Saldos de fim de mês**: ao importar, o saldo final do mês (e o do dia anterior ao início, quando o arquivo começa no dia 1º) é gravado em `saldos_bancarios`. O valor antigo fica na `auditoria`. Isso corrige os saldos de 31/07, 31/08 e 30/09 que estavam diferentes dos extratos.
- **Vínculos em grupo** (`conc_vincular_grupos`, `extrato_lancamentos.grupo`/`vinculo`, `titulos_pagar.conc_grupo`):
  - *pagamento*: uma ou mais saídas ↔ uma ou mais despesas antigas pagas (MGF/planilha), com somas iguais. A despesa recebe a conta do banco; data e valor pagos **não mudam**;
  - *transferência* entre contas próprias (uma saída e uma entrada de mesmo valor, até 3 dias): fica fora da DRE;
  - *estorno* (saída e entrada que se anulam na mesma conta, até 5 dias);
  - *aplicação/resgate*.
  Cada grupo é validado no banco; um título ou linha já usado é recusado. `conc_desfazer_grupo` desfaz.
- **Casar automaticamente** (aba Extrato): sugere transferências, estornos, aplicações, pagamentos 1:1 (até 7 dias), uma saída = 2 a 4 despesas e tarifas somadas. Mostra a lista antes de gravar. Com os extratos de ago–nov, casou 659 das 670 despesas MGF.
- **Fechamento diário** (aba nova): por conta, saldo inicial, entradas, saídas, saldo calculado, saldo do extrato e diferença de cada dia (`conc_dias`, só até o último dia coberto por extrato). "Fechar dias sem diferença" fecha em sequência e para na 1ª diferença (`conc_fechar_dias`). Um dia com diferença só fecha com justificativa. "Reabrir" (`conc_reabrir_dia`, com motivo) reabre aquele dia e os seguintes. Dia fechado não aceita linha nova de extrato. Tabela `conc_fechamentos`.

## Ações em lote (Fase 3)

Na lista do Contas a Pagar (modo Lista), o administrador marca as despesas pela caixinha de cada linha. A caixinha do cabeçalho marca as visíveis, e a barra do rodapé oferece "selecionar as N do filtro" (até 300). A barra mostra a quantidade, o valor e três ações:

- **Dar baixa:** mesma data e mesma conta bancária para todas. Cada despesa é baixada pelo saldo em aberto. São recusadas as já pagas, as canceladas, as com pagamento parcial e os lançamentos antigos (MGF/planilha). Juros, multa, desconto e baixa parcial continuam sendo feitos um a um.
- **Editar:** só os campos marcados mudam: categoria, departamento, cooperativa, fornecedor, placa e observação. **Datas e valores nunca mudam em lote.** Lançamentos antigos usam `pagar_editar_antigo`; as despesas do controle usam `pagar_salvar` (só esta). Os campos obrigatórios da categoria só são cobrados quando o lote muda categoria, placa ou cooperativa.
- **Cancelar:** motivo obrigatório. Só cancela despesa do controle em aberto, sem pagamento e fora de borderô.

Toda ação abre uma **prévia** (`pagar_lote`, `p_simular = true`). Ela aplica cada despesa num subbloco que é desfeito e lista as aceitas e as recusadas, com o motivo dado pelas mesmas funções da operação unitária. A gravação recebe só as aceitas e é **tudo ou nada**: se uma falhar, nada é gravado e a mensagem diz qual. Uma chave de idempotência impede gravar o mesmo lote duas vezes (duplo clique). Cada lote fica em `pagar_lotes`, e as linhas de `auditoria` gravadas durante o lote levam o `lote_id`.

## Conciliação bancária (tela simplificada)

A tela tem três partes:

1. **Contas:** um cartão por conta (Itaú, Hinova, Asaas) mostra, no período do topo, o percentual resolvido, quantas linhas faltam, até que dia o extrato foi importado e os meses sem extrato ("falta extrato: …"). Clicar escolhe a conta.
2. **Filtros:** A resolver · Resolvidos · Sem vínculo / conferidos · Tudo · Pagamentos do CAP sem extrato. O último é a antiga aba "Pagamentos do CAP", para pagamentos de dezembro em diante.
3. **Lista por dia** da conta escolhida. Cada dia mostra entradas, saídas, o saldo do banco e a situação do fechamento (fechado, diferença, a resolver ou pronto para fechar). No filtro "A resolver", o dia traz:
   - **Entradas somadas:** todos os créditos pendentes do dia viram uma linha só. **Conferir** grava o vínculo `recebimento`, que não cria título nem mexe no Contas a Receber. Ao lado aparece, para comparação, o total de receitas do MGF no mesmo dia.
   - **Sugestões** de `concSugerir`: tarifas somadas casadas com a tarifa do MGF, despesa antiga de mesmo valor, PIX que paga várias despesas, transferências entre contas próprias, envios devolvidos e aplicações. Cada uma tem **Aceitar**.
   - **Saídas sem sugestão:** **Resolver** abre o detalhe da linha (escolher despesa, baixar despesa em aberto) e **Sem vínculo** marca a linha com um motivo.

Os botões **Aceitar o dia** e **Aceitar todas as sugestões** gravam tudo de uma vez por `conc_vincular_grupos`. O banco confere cada grupo e recusa o que não fechar. O fechamento dos dias (`conc_dias` / `conc_fechar_dias`) aparece no topo da lista e em cada dia, com Justificar e Reabrir.

Extratos importados em 06/12/2026: Itaú de agosto a novembro, Hinova e Asaas de agosto a outubro. Novembro de Hinova e Asaas já estava no banco. Todos fecham com o saldo final do banco.

## Conciliação: Movimentação da Conta (modelo Omie)

Aba padrão da Conciliação. A aba antiga ficou como "Conferência por dia".

- **Layout do razão.** Começa com o SALDO ANTERIOR. Cada lançamento do extrato mostra Situação, Data, Cliente/Fornecedor, Conta, Categoria, Valor e Saldo acumulado. Cada dia fecha com uma linha SALDO, inclusive os dias sem movimento.
  - O saldo parte da abertura do primeiro extrato importado, como no fechamento diário.
  - Com uma conta só, a linha SALDO mostra a diferença para o saldo informado pelo banco, quando houver.
- **Situação.**
  - **Conciliado**: o lançamento está ligado a algo no sistema.
  - **Não conciliado**: a linha do extrato ainda está pendente.
  - **Atrasado**: conta a pagar do novo Contas a Pagar, ou conta a receber vencida a partir de 01/12, que ainda não apareceu no extrato. Não entra no saldo.
- **Filtros.** Conta (todas, consideradas no fluxo ou uma), período (de/até), situação e busca. O Excel sai no formato do Omie: Situação, Data, Cliente ou Fornecedor, Conta Corrente, Categoria, Valor, Saldo, Tipo de Documento, Documento, Origem e Observações (histórico do banco).
- **Categorizar = conciliar.** Na linha pendente, a tela sugere o nome e a categoria. Você pode trocar os dois. Ao clicar em Conciliar, um a um ou em lote ("Conciliar selecionadas"), o banco (`conc_classificar`) cria o lançamento já conciliado, sempre com a data e o valor do extrato:
  - **Saída** vira uma despesa paga (lançamento antigo, origem `conciliacao`).
  - **Entrada** vira uma receita recebida (`titulos_receber`, origem `conciliacao`) e **entra na DRE na hora**.
- **Sugestões.**
  - Vínculo com despesa já lançada (as mesmas regras do casamento automático): aparece como "Sugestão / Aceitar".
  - Tarifa: 5.03, com o banco como fornecedor. A placa e a cooperativa saem do nome do associado, só com correspondência exata e única na base.
  - Rendimento: 1.2.01.
  - Boleto ou PIX de boleto da Hinova: 1.1.01 "Boletos Hinova Pay".
  - Cobrança do Asaas: 1.1.01 com o nome do associado.
  - PIX recebido: 1.1.01 com o nome de quem pagou.
  - Transferência entre contas próprias: não vira despesa nem receita. Precisa do extrato da outra conta (use o botão ⋯).
- **Agrupamento.** Tarifas, e boletos da Hinova do mesmo dia, mesma conta, mesma categoria e mesmo nome viram **um** lançamento.
- **Sem duplicidade.**
  - Num dia que já tem receitas de associados do relatório MGF ou SGA, a entrada é só **conferida** (vínculo "recebimento"); nenhuma receita nova é criada.
  - Linha já tratada é recusada pelo banco.
- **Desfazer** (`conc_desfazer_grupo`) apaga a despesa ou receita que a conciliação criou e devolve a linha para pendente. Lançamentos que já existiam só perdem o vínculo.
- **Botão ⋯** abre o detalhe antigo: vincular a pagamento do Contas a Pagar, baixar uma despesa em aberto, transferência, estorno, sem vínculo.

### Relatório do SGA (data de crédito no banco)

Botão "Relatório SGA" (`receber_importar_sga`).

1. **Ler o arquivo.** Aceita Excel ou CSV. A tela acha a linha de cabeçalho e sugere as colunas, que você confere:
   - obrigatórias: data de crédito e valor pago;
   - opcionais: associado, placa, cooperativa, nosso número, vencimento, descrição.
2. **Simular.** Mostra o que vai ser importado e o comparativo **dia a dia: SGA × entradas do extrato**, com a diferença de cada dia.
3. **Importar.**
   - Cada linha vira uma receita recebida (origem `sga`, categoria 1.1.01) na data de crédito.
   - A cooperativa vem da coluna do relatório ou, se não vier, da base de placas (só correspondência exata).
   - No período, as receitas de associados (1.1.x) com origem MGF, SGA anterior ou conciliação são **substituídas**. O backup fica em `backup.bkp_titulos_receber_sga`.
   - As linhas do extrato continuam conciliadas.
   - Outras receitas não são tocadas.
4. **DRE.** Um mês com receitas do SGA conta como "no banco": a cópia fixa antiga do MGF não volta para a DRE.

Ainda falta um relatório real do SGA para confirmar os nomes das colunas.

## Tela "Conta a Pagar" (modelo Omie)

Para o administrador, abrir uma despesa do novo Contas a Pagar mostra uma tela única de consulta e edição. A tela antiga, só de leitura, continua para quem não opera e para despesas canceladas.

- **Cabeçalho**: fornecedor (com as iniciais), vencimento, valor com a parcela (ex.: 010/012), categoria, competência e conta corrente.
- **Abas**:
  - **Detalhes**: NF, emissão, documento fiscal, etapa, descrição, departamento, responsável, link do documento, observações, inclusão e última alteração (com o usuário).
  - **Departamentos / Rateio**: placa, cooperativa, voluntário, associado e rateio.
  - **Repetição**: resumo da série e parcelas clicáveis, com "Ir para a parcela 001". Num lançamento único, "Criar repetição".
  - **Pagamentos**: pagamentos com desconto, juros, multa e banco; totais já pago, descontos, juros e multas, e a pagar; botões Registrar e Cancelar pagamento (estorno).
  - **Integração bancária**: forma prevista, linha digitável, dados do fornecedor e dados para pagamento.
  - **Diversos**: número do documento, parcela, origem, código e histórico de alterações.
- **Ações à direita**: Salvar, Pagar agora, Duplicar (abre uma cópia para conferir e salvar), Criar repetição, Anexos, Histórico e Cancelar conta a pagar (só sem pagamento).
- As regras de validação não mudaram: são as mesmas de `cpSalvar` e das funções do banco.

## Separador de Boletos (Cobrança)

Menu **Cobrança › Separador de Boletos**, para todos os perfis. É a ferramenta que separa o "Relatório de Boletos" do SGA (.xls) em um PDF ou Excel por cooperativa e voluntário. Também tem a aba **Atendimento**, que busca o boleto pela placa ou pelo nome e monta a mensagem de WhatsApp. O arquivo fica em `ferramentas/separador-boletos.html` e roda **só no navegador**: nada é gravado no banco nem enviado para fora.

- **Genérica:** o nome e o logo vêm da empresa escolhida no topo do painel, pelo cadastro da empresa. Isso vale para o cabeçalho dos PDFs, os nomes dos arquivos ("<EMPRESA> - Boletos em aberto …zip"), as mensagens de WhatsApp e o link de reativação. Sem logo cadastrado, o PDF mostra o nome da empresa.
- **Ajustes por empresa:** nome no arquivo, separar por voluntário, arquivo geral, % de ganhos, prazo para pagar sem reativação (padrão de 5 dias) e formato. Ficam salvos no navegador, separados por empresa. A Agibens começa com os ajustes do HTML antigo; as outras empresas começam do zero, com a lista montada a partir do próprio relatório.
- **Boletos em PDF:** marcando "Incluir os boletos em PDF", o zip traz a lista e o `BAIXAR BOLETOS.bat`, que é genérico: acha sozinho a pasta "… - Boletos em aberto" mais recente em Downloads.
- **Visual:** segue os tokens do painel (cores, fontes, cartões, botões) e o modo escuro.

## Conta HUB (Fase 6, a partir de 01/12/2026)
- **Envio para a HUB** (semanal, caução etc.): despesa no Contas a Pagar com a categoria **4.1.02 Adiantamentos à HUB** (grupo 4, patrimonial), baixada pelo banco de onde o dinheiro saiu. Casa com o extrato na conciliação como qualquer pagamento e **fica fora da DRE e do Fluxo**.
- **Gasto feito pela HUB**: despesa normal (categoria, placa, cooperativa, rateio), baixada pela conta **HUB — Adiantamentos** (`contas_bancarias.tipo = 'adiantamento'`). Entra na DRE e na Performance Comercial na data em que a HUB pagou.
- A conta HUB não tem extrato: fica fora da conciliação (contas e pagamentos), dos saldos bancários e do Fluxo. O banco recusa pagar um envio (grupo 4) pela própria conta HUB.
- **Tela Financeiro › Conta HUB** (Administrador e Financeiro): mês a mês, saldo inicial, envios pagos, envios programados, despesas pagas pela HUB (com comprovante), saldo final e totais por categoria e por cooperativa. Exporta a prestação de contas em Excel e PDF (uso interno).
- **Notas fiscais pendentes** (na mesma tela e na exportação): todos os gastos pagos pela HUB, de qualquer mês, com situação do documento "Pendente" (ou sem situação e sem comprovante), com placa, associado, cooperativa e valor. Na lista de despesas do mês aparece "NF pendente" ao lado do comprovante.
- Saldo inicial da HUB: zero, desde o primeiro envio (28/09/2026). Em 15/12 todos os envios desde setembro (e os programados de dezembro) passaram para 4.1.02, sem rateio, com datas e valores mantidos. Os de set–nov são lançamentos antigos (sem `pagar_pagamentos`): a tela Conta HUB os conta pela data e pelo valor pagos do próprio título.
- Gastos da HUB: lançados a partir da planilha "Controle Pagamentos à Vista" (origem `hub_planilha`), um título por guincho, 2.2.01, competência e data de pagamento = data de conclusão, placa/cooperativa da base (100%), NF anexada como comprovante quando existe (pasta Drive "05 - Notas Hub", por mês).

## Recibo de pagamento
- Botão **Gerar recibo** na tela da despesa (ações à direita) e no detalhe. Só administrador, só Agibens, e não aparece em despesa cancelada.
- Baixa um PDF no modelo do recibo da Agibens: "Eu, NOME, CPF/CNPJ…, declaro que recebi de AGIBENS…", valor por extenso, Discriminação (descrição da despesa) e Pagamentos recebidos (cada pagamento não estornado: data, forma e banco da conta, valor), local e data, linha de assinatura com nome e CPF/CNPJ.
- Despesa ainda não paga: sai com o vencimento e o valor previsto, depois de um aviso. Fornecedor sem CPF/CNPJ também avisa antes.
- **Número** `R2026-NNN` (`pagar_recibo_numero`, tabela `pagar_recibos`): um por despesa, reservado na primeira geração e repetido nas seguintes. Continua depois do maior número já usado no ano, inclusive dos recibos feitos à mão que estão no Drive (`pagar_documentos_drive`), e reinicia em janeiro.
- Nome do arquivo no padrão do Drive (`AAAA-MM-DD_Nome_Valor_Recibo_R2026-NNN_Descricao.pdf`), para o recibo assinado se ligar sozinho à despesa.

## Banco de dados (migrations em `supabase/migrations`)

| Arquivo | Conteúdo |
|---|---|
| `20261206_00_seguranca_backups_logs.sql` | Backups `bkp_*` movidos para o schema `backup` (sem acesso pela API). Funções de trigger do borderô deixam de ser chamáveis. `logs` passa a não aceitar edição. |
| `20261206_01_pagar_estrutura.sql` | Tabelas `fornecedores`, `departamentos`, `pagar_series`, `feriados`, `pagar_pagamentos` e `auditoria`. Novas colunas em `titulos_pagar`. Triggers de auditoria. |
| `20261206_02_pagar_regras_funcoes.sql` | Escrita em `titulos_pagar` só para admin. Proteção dos campos derivados. Funções `pagar_salvar`, `pagar_registrar_pagamento`, `pagar_estornar_pagamento`, `pagar_cancelar` e `pagar_recalcular`. |
| `20261206_03_sync_fluxo_v10_corte.sql` | `sync_fluxo_v10` só mexe no Contas a Pagar legado com vencimento **antes de 01/12/2026**. Receber e saldos não mudam. |
| `20261206_04_carga_agenda_planilha_v10.sql` | Carga da Agenda de Pagamentos com vencimento ≥ 01/12/2026: 109 títulos, R$ 370.255,85. 21 vieram marcados como pagos (R$ 49.260,87). As 84 linhas espelho antigas da sincronização foram copiadas para `backup.titulos_pagar_sync_espelho_20261206` e removidas. |
| `20261206_05_conciliacao_estrutura.sql` | Tabela `extrato_lancamentos` (linhas do OFX, só admin lê). Vínculo `pagar_pagamentos.extrato_id`. Colunas de extrato em `importacoes` e `contas_bancarias.ofx_acctid`. Funções `conc_importar`, `conc_casar_auto`, `conc_vincular`, `conc_baixar_titulo`, `conc_desvincular` e `conc_ignorar`. |
| `20261206_06_conciliacao_manual.sql` | Conciliação manual sem OFX: colunas `conciliado_manual`, `conciliado_manual_em` e `conciliado_manual_por` em `pagar_pagamentos` e função `conc_marcar_pagamento`. |
| `20261206_07_cap_conta_boleto_fornecedor.sql` | `titulos_pagar.conta_bancaria_id` e `linha_digitavel`; `fornecedores.recebe_por` e `hinova_cadastrado`; `pagar_salvar` grava a conta (valida a empresa) e a linha digitável. |
| `20261206_08_cap_cooperativa_rateio.sql` | Tabelas `cooperativas` e `voluntarios` (RLS admin, auditoria); `titulos_pagar.voluntario`, `associado` e `rateio`; `pagar_campos_faltando`; `pagar_salvar` valida os obrigatórios, o rateio (soma 100%) e o cadastro de cooperativas. |
| `20261206_09_cap_centro_vira_departamento.sql` | Cada centro da planilha vira departamento e os títulos do Contas a Pagar passam a apontar para ele. |
| `20261206_11_cap_documentos_drive.sql` | Documentos do Drive: tabela `pagar_documentos_drive`, leitura do nome do arquivo, vínculo automático e manual, sincronização por chave. Também a regra das contas coletivas em `pagar_campos_faltando`. |
| `20261206_12_cap_base_placas.sql` | Base de placas do SGA (`placas`) e importação com prévia (`placas_importar`). |
| `20261206_17_importar_receitas_mgf.sql` | `receber_importar_mgf`: receitas recebidas do relatório MGF, com prévia, cancelamento do que havia no período e backup. |
| `20261206_16_editar_lancamento_antigo.sql` | `pagar_editar_antigo`: corrige dados de lançamentos antigos, sem tocar datas, valores e situação, com auditoria. |
| `20261206_15_importar_relatorio_mgf.sql` | `pagar_importar_mgf` (relatório MGF com prévia, sobreposição do período e backup) e `mgf__norm`. |
| `20261206_14_fase1_serie_escopo.sql` | `pagar_salvar` aceita o escopo `serie` (toda a série, só parcelas em aberto e sem pagamento). |
| `20261206_13_fase0_seguranca_travas.sql` | Fase 0 da auditoria: contas bancárias, saldos e Contas a Receber só o administrador grava; borderô só Administrador e Financeiro (`pode_operar_bordero`); `sync_log` só o administrador lê; `search_path` fixo nas funções do Drive; trigger `titulos_pagar_trava_pago` (despesa paga não muda vencimento nem valor). |
| `20261206_18_conciliacao_ago_nov_fechamento.sql` | Conciliação desde 01/08: saldo inicial e período em `importacoes`; saldo, ordem, grupo e vínculo em `extrato_lancamentos`; `titulos_pagar.conc_grupo`; tabela `conc_fechamentos`; `conc_importar` (confere o fechamento do arquivo e grava os saldos de fim de mês), `conc_vincular_grupos`, `conc_desfazer_grupo`, `conc_dias`, `conc_fechar_dias` e `conc_reabrir_dia`. |
| `20261206_19_pagar_lote.sql` | Fase 3: tabela `pagar_lotes`, `auditoria.lote_id` e `pagar_lote` (prévia e gravação tudo-ou-nada de baixa, edição e cancelamento em lote, reaproveitando as funções unitárias). |
| `20261206_20_pagar_lote_obrigatorios.sql` | No lote, `pagar_salvar` só cobra os campos obrigatórios da categoria quando o lote muda categoria, placa ou cooperativa. |
| `20261206_21_conc_recebimento_dia.sql` | Conciliação: vínculo `recebimento` (entradas de um dia, de uma conta, conferidas pela soma) em `conc__grupo` e na restrição de `extrato_lancamentos.vinculo`. |
| `20261208_22_fornecedor_dispensa_dados_veiculo.sql` | `fornecedores.dispensa_dados_veiculo`: o fornecedor marcado (HUB) dispensa placa, cooperativa, voluntário e associado mesmo em sinistro, assistência e rastreador (`pagar_salvar` e a tela). |
| `20261208_23_pagar_rateio_placa.sql` | `pagar_salvar` aceita rateio por placa (`{placa, cooperativa, valor}` por linha): valida placas distintas, cooperativa cadastrada em cada linha e soma = valor da despesa; calcula o `pct`. |
| `20261208_24_conta_hub.sql` | `contas_bancarias.tipo` (banco/adiantamento), conta 4.1.02 Adiantamentos à HUB, conta "HUB — Adiantamentos" e trava em `pagar_registrar_pagamento` (envio não sai da própria conta HUB). |
| `20261216_30_conc_recuperacao_sinistro.sql` | Conciliação: entrada pode ser Recuperação de Sinistro (2.1.06/2.1.99) com placa obrigatória (0km: `0KM` + associado); `conc_classificar` preenche cooperativa, associado e voluntário pela base e grava o voluntário. |
| `20261216_29_associado_0km.sql` | Veículo 0km: `placas.placa` aceita vazio (índice único por associado + matrícula); `placas_importar` guarda as linhas sem placa com nome e informa `zero_km`; `pagar_salvar` aceita linha `0KM` + associado no rateio por placa. |
| `20261206_10_cap_criar_serie.sql` | `pagar_criar_serie`: transforma um lançamento solto em repetição, aproveitando os lançamentos soltos já existentes nas datas seguintes (com prévia). |

Todas as funções de escrita conferem a permissão no banco. A tela só esconde botões, o que não é segurança.

## Pendências e limitações conhecidas
- **21 pagamentos da carga**: a planilha não informa a data real nem a conta. Foram gravados com **data = vencimento** e **sem conta bancária**, com observação "conferir". Ajuste: estorne e registre de novo com a data e a conta corretas.
- **3 títulos sem fornecedor** na planilha (linhas 75–77, Indenização de R$ 16.600 cada) foram gravados como "(SEM FORNECEDOR NA PLANILHA)".
- **Placas como fornecedor**: linhas cujo fornecedor na planilha é só a placa (ex.: QBP4C45) mantêm a placa como fornecedor.
- **Possível duplicidade com a base antiga**: 2 títulos legados (CAP-166 ITAU Tarifas R$ 143,47, venc. 01/12, e CAP-170 CLARO R$ 107,48, venc. 05/12, ambos "Pago") coincidem com as linhas 36 e 38 da Agenda importada. Eles não foram alterados (fora do escopo da carga) e precisam ser conferidos.
- **Ainda não feito**: etapa 3 da conciliação (tarifas lançadas direto do extrato, regras aprendidas), geração automática de títulos a partir de Dívidas, calendário de feriados (tabela criada, sem dados) e fluxo diário. Pendentes por decisão: Reserva, Jornada/Sinistro e aba Desconto.
- **Parcial em outras telas**: a previsão diária de caixa já usa o saldo; listas do report diário e do dashboard ainda mostram o valor cheio do título parcialmente pago.
- **Segurança (painel Supabase)**: ativar *Leaked password protection* em Authentication › Settings.

## Telas reorganizadas (17/12/2026)

- Lista: sem os cards de totais; avisos de dados pendentes e de nota fiscal viram etiquetas na barra (clicar filtra); botão "Tela cheia" (Esc volta).
- Importar relatório MGF e Cooperativas, voluntários e placas ficam em Administração › Contas a Pagar.
- Despesa: sem avatar, Etapa, Descrição, Responsável e botão Anexos (os valores antigos continuam gravados). CPF/CNPJ ao lado do fornecedor. "Data prevista de pagamento" (`titulos_pagar.data_prevista`, migração 33) no lugar da Competência, que foi para Diversos (em branco = mês do vencimento). Documento fiscal e comprovantes na lateral direita. Linha digitável só com forma de pagamento Boleto.
- Categoria 2.2.07 Administração de Base: exige só a cooperativa.
