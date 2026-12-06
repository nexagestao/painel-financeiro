-- ===== Contas a Pagar: importação do relatório MGF (Hinova) de despesas PAGAS =====
-- Para carregar meses anteriores à virada (01/12/2026) com os pagamentos reais.
-- A tela lê o arquivo (e junta blocos repetidos); esta função, num período escolhido:
--   * deixa de fora transferências entre contas e aplicações financeiras (não são despesa);
--   * classifica a categoria pelo nome da descrição (plano de contas + apelidos aprovados);
--   * SOBREPÕE o que havia no período: lançamentos antigos (fora do controle de pagamentos)
--     são CANCELADOS com motivo; importações MGF anteriores do mesmo período são substituídas.
--     Tudo vai antes para backup.bkp_titulos_pagar_mgf. Despesas do controle de pagamentos
--     (lançadas no sistema) nunca são tocadas.
-- p_simular = true só calcula a prévia.
create table if not exists backup.bkp_titulos_pagar_mgf as
  select now() as copiado_em, null::uuid as carga_mgf_id, t.* from public.titulos_pagar t where false;

create or replace function public.mgf__norm(s text) returns text
language sql immutable set search_path to 'public' as $$
  select trim(regexp_replace(upper(translate(coalesce(s,''),
    'áàâãäéèêëíìîïóòôõöúùûüçÁÀÂÃÄÉÈÊËÍÌÎÏÓÒÔÕÖÚÙÛÜÇ','aaaaaeeeeiiiiooooouuuucAAAAAEEEEIIIIOOOOOUUUUC')), '[^A-Z0-9]+', ' ', 'g'));
$$;

create or replace function public.pagar_importar_mgf(p_empresa uuid, p_arquivo text, p_ini date, p_fim date,
  p_linhas jsonb, p_simular boolean default true)
returns jsonb language plpgsql security definer set search_path to 'public' as $$
declare
  v_imp uuid; res jsonb; n_canc int; n_subst int; n_ins int;
  apelidos jsonb := '{"TARIFA DE BOLETO":"5.03","TARIFAS DE EMISSAO DE BOLETOS":"5.03","CAPTACAO POR PLACA":"3.1.05",
    "MAO DE OBRA":"2.1.03","MAO DE OBRA FUNILARIA":"2.1.03","PRO LABORE DE SOCIOS DIRETORES":"3.2.06","GUINCHO REBOQUE":"2.2.01",
    "SUPERMERCADO":"3.3.4.02","EMPRESTIMOS E FINANCIAMENTOS":"4.2.02","VIAGEM":"3.3.6.03","SEGURO DE RESPONSABILIDADE CIVIL DAO":"2.1.07",
    "SINDICANCIA":"2.1.05","AJUDA PROFISSIONAL":"3.1.04","BRINDES E EVENTOS COMERCIAIS":"3.1.03",
    "ASSOCIACOES DE CLASSE E CONTRIBUICOES INSTITUCIONAIS":"3.3.5.04","DEVOLUCOES E ESTORNOS":"5.01",
    "DESPESAS DE OCUPACAO MANUTENCAO E REPAROS TELEFONIA":"3.3.1.06"}';
begin
  if not pagar_pode_operar(p_empresa) then raise exception 'Sem permissão para importar.'; end if;
  if p_ini is null or p_fim is null or p_fim < p_ini then raise exception 'Informe o período (início e fim).'; end if;
  if p_fim >= date '2026-12-01' then raise exception 'O relatório MGF é só para meses antes de 01/12/2026: a partir daí as despesas são lançadas no sistema.'; end if;
  if jsonb_typeof(p_linhas) <> 'array' or jsonb_array_length(p_linhas) = 0 then raise exception 'Arquivo sem linhas.'; end if;

  drop table if exists _mgf; drop table if exists _alvo;
  create temp table _mgf on commit drop as
  select (j->>'pgto')::date pgto, coalesce(nullif(j->>'venc','')::date, (j->>'pgto')::date) venc,
         coalesce(nullif(trim(j->>'forn'),''), '(sem fornecedor)') forn, nullif(trim(j->>'desc'),'') descr, nullif(trim(j->>'nf'),'') nf,
         nullif(trim(j->>'depto'),'') depto, nullif(trim(j->>'coop'),'') coop,
         nullif(regexp_replace(upper(coalesce(j->>'placa','')),'[^A-Z0-9]','','g'),'') placa,
         nullif(concat_ws(' | ', nullif(trim(j->>'ctrl'),''), nullif(trim(j->>'obs'),'')),'') obs,
         round(coalesce((j->>'valor_parcela')::numeric, (j->>'valor_pago')::numeric),2) parcela, round((j->>'valor_pago')::numeric,2) pago,
         mgf__norm(j->>'desc') dn, (j->>'linha') linha
    from jsonb_array_elements(p_linhas) j
   where (j->>'pgto')::date between p_ini and p_fim and (j->>'valor_pago')::numeric > 0;
  alter table _mgf add column fora boolean, add column conta text, add column dep uuid;
  update _mgf set fora = (dn like '%TRANSFER%' or dn like '%APLICACAO%' or dn like '%RESGATE%') where true;
  update _mgf m set conta = coalesce(apelidos->>m.dn,
      (select p.codigo from plano_contas p where (p.empresa_id = p_empresa or p.empresa_id is null)
          and mgf__norm(p.nome) = m.dn and p.codigo ~ '^[0-9]+\.[0-9]+' order by length(p.codigo) desc limit 1))
   where not fora;
  update _mgf m set dep = (select d.id from departamentos d where d.empresa_id = p_empresa and mgf__norm(d.nome) = mgf__norm(m.depto) limit 1) where true;

  -- o que será sobreposto no período
  create temp table _alvo on commit drop as
  select t.id, coalesce(t.origem = 'mgf', false) mgf, t.status, coalesce(t.pagamento, t.vencimento) d, coalesce(nullif(t.valor_pago,0), t.valor_previsto) v
    from titulos_pagar t
   where t.empresa_id = p_empresa and not t.controle_pagamentos and t.status <> 'Cancelado'
     and ((t.status = 'Pago' and t.pagamento between p_ini and p_fim)
       or (t.status <> 'Pago' and t.vencimento between p_ini and p_fim));

  res := jsonb_build_object('simulado', p_simular, 'periodo', jsonb_build_array(p_ini, p_fim),
    'linhas_no_periodo', (select count(*) from _mgf),
    'despesas', (select count(*) from _mgf where not fora), 'valor_despesas', (select coalesce(sum(pago),0) from _mgf where not fora),
    'por_mes', (select coalesce(jsonb_agg(z order by z->>'mes'),'[]') from (select jsonb_build_object('mes', to_char(pgto,'YYYY-MM'), 'qtd', count(*), 'valor', sum(pago)) z
                 from _mgf where not fora group by to_char(pgto,'YYYY-MM')) s),
    'fora_dre', (select coalesce(jsonb_agg(jsonb_build_object('data', pgto, 'descricao', descr, 'valor', pago) order by pgto),'[]') from _mgf where fora),
    'sem_categoria', (select coalesce(jsonb_agg(jsonb_build_object('data', pgto, 'descricao', descr, 'fornecedor', forn, 'valor', pago) order by pgto),'[]') from _mgf where not fora and conta is null),
    'cancelar', (select count(*) from _alvo where not mgf), 'valor_cancelar', (select coalesce(sum(v),0) from _alvo where not mgf),
    'cancelar_abertos', (select count(*) from _alvo where not mgf and status <> 'Pago'),
    'substituir_mgf', (select count(*) from _alvo where mgf));
  if p_simular then return res; end if;

  insert into importacoes(empresa_id, arquivo, abas, novos, atualizados, rejeitados, pendencias, status, usuario_id)
  values (p_empresa, coalesce(nullif(p_arquivo,''),'relatório MGF'), 'Relatório MGF (despesas pagas) '||to_char(p_ini,'DD/MM/YYYY')||'–'||to_char(p_fim,'DD/MM/YYYY'),
          (select count(*) from _mgf where not fora), 0, (select count(*) from _mgf where fora),
          (select count(*) from _mgf where not fora and conta is null), 'concluida', auth.uid())
  returning id into v_imp;

  insert into backup.bkp_titulos_pagar_mgf select now(), v_imp, t.* from titulos_pagar t where t.id in (select id from _alvo);
  perform set_config('nexa.interno','1',true);
  delete from titulos_pagar where id in (select id from _alvo where mgf);
  get diagnostics n_subst = row_count;
  update titulos_pagar set status = 'Cancelado', cancelado_em = now(), cancelado_por = auth.uid(),
         cancelamento_motivo = 'Substituído pelos pagamentos reais do relatório MGF ('||coalesce(nullif(p_arquivo,''),'arquivo')||')'
   where id in (select id from _alvo where not mgf);
  get diagnostics n_canc = row_count;
  -- documento = referência única da linha do relatório (o MGF tem lançamentos legítimos iguais: mesma data, fornecedor e valor)
  insert into titulos_pagar (empresa_id, documento, vencimento, pagamento, fornecedor, descricao, nota_fiscal, conta_codigo, centro, departamento_id,
         valor_previsto, valor_pago, juros, desconto, status, cooperativa, placa, observacao, origem, controle_pagamentos, importacao_id)
  select p_empresa, 'MGF '||left(v_imp::text,8)||' · '||coalesce(linha, (row_number() over ())::text), venc, pgto, forn, descr, nf, conta, depto, dep, greatest(parcela, pago), pago,
         greatest(pago - parcela, 0), greatest(parcela - pago, 0), 'Pago', coop, placa,
         concat_ws(' | ', obs, 'Importado do relatório MGF ('||coalesce(nullif(p_arquivo,''),'arquivo')||coalesce(', linha '||linha,'')||')'), 'mgf', false, v_imp
    from _mgf where not fora;
  get diagnostics n_ins = row_count;
  perform set_config('nexa.interno','0',true);
  return res || jsonb_build_object('importacao_id', v_imp, 'inseridas', n_ins, 'canceladas', n_canc, 'substituidas', n_subst);
end $$;
revoke all on function public.pagar_importar_mgf(uuid, text, date, date, jsonb, boolean) from public, anon;
grant execute on function public.pagar_importar_mgf(uuid, text, date, date, jsonb, boolean) to authenticated;
revoke all on function public.mgf__norm(text) from public, anon;
grant execute on function public.mgf__norm(text) to authenticated;
