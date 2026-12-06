-- ===== Importação do relatório MGF (Hinova): RECEITAS RECEBIDAS =====
-- Complementa pagar_importar_mgf (despesas). Linhas "PAGA" + "CONTAS A RECEBER" do mesmo
-- relatório entram como títulos a receber "Recebido" (data e valor do recebimento), para a
-- DRE (regime de caixa) dos meses anteriores a 01/12/2026.
--   * transferências entre contas, aplicações e resgates ficam fora (não são receita);
--   * categoria pelo nome da descrição (plano de contas, grupo 1) + apelidos;
--   * SOBREPÕE o período: o que havia (previsões e baixas antigas da planilha) é CANCELADO
--     com motivo; importações MGF anteriores do período são substituídas.
--     Tudo vai antes para backup.bkp_titulos_receber_mgf.
-- p_simular = true só calcula a prévia.
alter table public.titulos_receber add column if not exists origem text;

create table if not exists backup.bkp_titulos_receber_mgf as
  select now() as copiado_em, null::uuid as carga_mgf_id, t.* from public.titulos_receber t where false;

create or replace function public.receber_importar_mgf(p_empresa uuid, p_arquivo text, p_ini date, p_fim date,
  p_linhas jsonb, p_simular boolean default true)
returns jsonb language plpgsql security definer set search_path to 'public' as $$
declare
  v_imp uuid; res jsonb; n_canc int; n_subst int; n_ins int;
  apelidos jsonb := '{"FECHAMENTO":"1.1.01","ADESAO":"1.1.02","RENDIMENTO DE APLICACOES":"1.2.01"}';
begin
  if not pagar_pode_operar(p_empresa) then raise exception 'Sem permissão para importar.'; end if;
  if p_ini is null or p_fim is null or p_fim < p_ini then raise exception 'Informe o período (início e fim).'; end if;
  if p_fim >= date '2026-12-01' then raise exception 'O relatório MGF é só para meses antes de 01/12/2026.'; end if;
  if jsonb_typeof(p_linhas) <> 'array' or jsonb_array_length(p_linhas) = 0 then raise exception 'Arquivo sem receitas.'; end if;

  drop table if exists _mgfr; drop table if exists _alvor;
  create temp table _mgfr on commit drop as
  select (j->>'pgto')::date pgto, coalesce(nullif(j->>'venc','')::date, (j->>'pgto')::date) venc,
         coalesce(nullif(trim(j->>'forn'),''), '(sem nome)') cli, nullif(trim(j->>'desc'),'') descr,
         nullif(trim(j->>'depto'),'') depto, nullif(trim(j->>'coop'),'') coop,
         nullif(concat_ws(' | ', nullif(trim(j->>'ctrl'),''), nullif(trim(j->>'obs'),'')),'') obs,
         round(coalesce((j->>'valor_parcela')::numeric, (j->>'valor_pago')::numeric),2) parcela, round((j->>'valor_pago')::numeric,2) pago,
         mgf__norm(j->>'desc') dn, (j->>'linha') linha, row_number() over () rn
    from jsonb_array_elements(p_linhas) j
   where (j->>'pgto')::date between p_ini and p_fim and (j->>'valor_pago')::numeric > 0;
  alter table _mgfr add column fora boolean, add column conta text;
  update _mgfr set fora = (dn like '%TRANSFER%' or dn like '%APLICACAO%' or dn like '%RESGATE%') where true;
  update _mgfr m set conta = coalesce(apelidos->>m.dn,
      (select p.codigo from plano_contas p where (p.empresa_id = p_empresa or p.empresa_id is null)
          and mgf__norm(p.nome) = m.dn and p.codigo ~ '^1\.[0-9]+' order by length(p.codigo) desc limit 1))
   where not fora;

  create temp table _alvor on commit drop as
  select t.id, coalesce(t.origem = 'mgf', false) mgf, t.status, coalesce(nullif(t.valor_recebido,0), t.valor_previsto) v
    from titulos_receber t
   where t.empresa_id = p_empresa and t.status <> 'Cancelado'
     and ((t.status = 'Recebido' and t.recebimento between p_ini and p_fim)
       or (t.status <> 'Recebido' and t.vencimento between p_ini and p_fim));

  res := jsonb_build_object('simulado', p_simular, 'periodo', jsonb_build_array(p_ini, p_fim),
    'receitas', (select count(*) from _mgfr where not fora), 'valor_receitas', (select coalesce(sum(pago),0) from _mgfr where not fora),
    'por_mes', (select coalesce(jsonb_agg(z order by z->>'mes'),'[]') from (select jsonb_build_object('mes', to_char(pgto,'YYYY-MM'), 'qtd', count(*), 'valor', sum(pago)) z
                 from _mgfr where not fora group by to_char(pgto,'YYYY-MM')) s),
    'por_categoria', (select coalesce(jsonb_agg(z order by z->>'conta'),'[]') from (select jsonb_build_object('conta', coalesce(conta,'-'),
                 'nome', coalesce((select p.nome from plano_contas p where p.codigo = conta and (p.empresa_id = p_empresa or p.empresa_id is null) limit 1),'Sem categoria'),
                 'qtd', count(*), 'valor', sum(pago)) z from _mgfr where not fora group by conta) s),
    'fora_dre', (select coalesce(jsonb_agg(jsonb_build_object('data', pgto, 'descricao', descr, 'valor', pago) order by pgto),'[]') from _mgfr where fora),
    'sem_categoria', (select coalesce(jsonb_agg(jsonb_build_object('data', pgto, 'descricao', descr, 'cliente', cli, 'valor', pago) order by pgto),'[]') from _mgfr where not fora and conta is null),
    'cancelar', (select count(*) from _alvor where not mgf), 'valor_cancelar', (select coalesce(sum(v),0) from _alvor where not mgf),
    'cancelar_abertos', (select count(*) from _alvor where not mgf and status <> 'Recebido'),
    'substituir_mgf', (select count(*) from _alvor where mgf));
  if p_simular then return res; end if;

  insert into importacoes(empresa_id, arquivo, abas, novos, atualizados, rejeitados, pendencias, status, usuario_id)
  values (p_empresa, coalesce(nullif(p_arquivo,''),'relatório MGF'), 'Relatório MGF (receitas recebidas) '||to_char(p_ini,'DD/MM/YYYY')||'–'||to_char(p_fim,'DD/MM/YYYY'),
          (select count(*) from _mgfr where not fora), 0, (select count(*) from _mgfr where fora),
          (select count(*) from _mgfr where not fora and conta is null), 'concluida', auth.uid())
  returning id into v_imp;

  insert into backup.bkp_titulos_receber_mgf select now(), v_imp, t.* from titulos_receber t where t.id in (select id from _alvor);
  delete from titulos_receber where id in (select id from _alvor where mgf);
  get diagnostics n_subst = row_count;
  update titulos_receber set status = 'Cancelado',
         observacao = concat_ws(' | ', nullif(observacao,''), 'Cancelado: substituído pelos recebimentos reais do relatório MGF ('||coalesce(nullif(p_arquivo,''),'arquivo')||')')
   where id in (select id from _alvor where not mgf);
  get diagnostics n_canc = row_count;
  insert into titulos_receber (empresa_id, vencimento, recebimento, cliente, documento, descricao, conta_codigo, centro,
         valor_previsto, valor_recebido, juros, desconto, status, cooperativa, observacao, origem, importacao_id)
  select p_empresa, venc, pgto, cli, 'MGF '||left(v_imp::text,8)||' · '||coalesce(linha, rn::text), descr, conta, depto,
         greatest(parcela, pago), pago, greatest(pago - parcela, 0), greatest(parcela - pago, 0), 'Recebido', coop,
         concat_ws(' | ', obs, 'Importado do relatório MGF ('||coalesce(nullif(p_arquivo,''),'arquivo')||coalesce(', linha '||linha,'')||')'), 'mgf', v_imp
    from _mgfr where not fora;
  get diagnostics n_ins = row_count;
  return res || jsonb_build_object('importacao_id', v_imp, 'inseridas', n_ins, 'canceladas', n_canc, 'substituidas', n_subst);
end $$;
revoke all on function public.receber_importar_mgf(uuid, text, date, date, jsonb, boolean) from public, anon;
grant execute on function public.receber_importar_mgf(uuid, text, date, date, jsonb, boolean) to authenticated;
