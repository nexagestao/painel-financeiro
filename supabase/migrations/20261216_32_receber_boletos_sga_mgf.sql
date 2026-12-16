-- ===== Receita de boletos: relatório SGA + relatório MGF (Resultado) cruzados, baixa e conciliação =====
-- A tela lê os dois arquivos, cruza linha a linha (associado + valor + data de crédito) e manda só as
-- linhas que batem, já juntas: do SGA vêm matrícula, placa(s), cooperativa e voluntário; do MGF vêm
-- nosso número, tarifa e parcela. A receita vale pela DATA DE CRÉDITO no banco (decisão da Gabi, 16/12).
--
-- receber_importar_boletos, no período escolhido:
--   1) substitui as receitas de boleto já lançadas (origem mgf/sga, e as criadas pela conciliação na
--      conta Hinova Pay), com backup em backup.bkp_titulos_receber_sga;
--   2) remove os "gêmeos" lançados ANTES do período pela data de pagamento (carga MGF antiga):
--      mesmo associado e valor, recebimento entre o pagamento e a véspera do crédito. Assim o boleto
--      pago em 30/11 e creditado em 01/12 não fica duplicado. A categoria do gêmeo é mantida
--      (ex.: recuperação de sinistro 2.1.99);
--   3) grava cada boleto como receita recebida (origem 'sga') na data de crédito;
--   4) concilia sozinho cada dia em que a soma dos boletos bate com as entradas de boleto do extrato
--      da conta Hinova Pay (vínculo 'recebimento'; as receitas do dia ficam ligadas ao grupo, e
--      "desfazer" só solta, não apaga). Dia que não bate fica pendente e aparece na prévia.
-- p_simular = true só calcula a prévia.

create or replace function public.receber_importar_boletos(p_empresa uuid, p_arquivo text, p_ini date, p_fim date,
  p_linhas jsonb, p_simular boolean default true)
returns jsonb language plpgsql security definer set search_path to 'public' as $function$
declare v_imp uuid; res jsonb; n_subst int := 0; n_gem int := 0; n_ins int := 0; n_conc int := 0;
  v_conta uuid; d record; g uuid; v_ids uuid[];
begin
  if not pagar_pode_operar(p_empresa) then raise exception 'Sem permissão para importar.'; end if;
  if p_ini is null or p_fim is null or p_fim < p_ini then raise exception 'Informe o período (início e fim).'; end if;
  if p_fim > current_date then raise exception 'O período não pode passar de hoje.'; end if;
  if jsonb_typeof(p_linhas) <> 'array' or jsonb_array_length(p_linhas) = 0 then raise exception 'Nenhum boleto para importar.'; end if;
  select id into v_conta from contas_bancarias where empresa_id = p_empresa and banco ilike '%hinova%' and tipo <> 'adiantamento' order by ativa desc nulls last limit 1;

  drop table if exists _bol; drop table if exists _gem; drop table if exists _subst; drop table if exists _ext;
  create temp table _bol on commit drop as
  select nullif(j->>'data_credito','')::date dc, nullif(j->>'data_pagamento','')::date dp, nullif(j->>'vencimento','')::date venc,
         round(nullif(j->>'valor','')::numeric, 2) valor, round(coalesce(nullif(j->>'tarifa','')::numeric, 0), 2) tarifa,
         coalesce(nullif(trim(j->>'associado'),''), '(sem nome)') assoc, mgf__norm(j->>'associado') an,
         nullif(trim(j->>'matricula'),'') matricula,
         nullif(upper(regexp_replace(split_part(trim(coalesce(j->>'placas','')),' ',1),'[^A-Za-z0-9]','','g')),'') placa,
         nullif(trim(j->>'placas'),'') placas, nullif(trim(j->>'cooperativa'),'') coop, nullif(trim(j->>'voluntario'),'') vol,
         nullif(trim(j->>'nosso_numero'),'') nn, nullif(trim(j->>'parcela'),'') parcela,
         j->>'linha' linha, row_number() over () rn
    from jsonb_array_elements(p_linhas) j;
  alter table _bol add column motivo text, add column conta text default '1.1.01', add column gemeo uuid, add column gemeo_data date;
  update _bol set motivo = 'sem data de crédito' where dc is null;
  update _bol set motivo = 'fora do período' where motivo is null and dc not between p_ini and p_fim;
  update _bol set motivo = 'sem valor' where motivo is null and coalesce(valor,0) <= 0;
  update _bol b set coop = (select p.cooperativa from placas p where p.empresa_id = p_empresa and p.placa = b.placa limit 1)
   where motivo is null and coop is null and placa is not null;
  update _bol b set vol = (select p.voluntario from placas p where p.empresa_id = p_empresa and p.placa = b.placa limit 1)
   where motivo is null and vol is null and placa is not null;

  -- gêmeos: receita do mesmo boleto lançada antes do período pela data de pagamento
  create temp table _gem on commit drop as
  with b as (select rn, an, valor, dp, dc, row_number() over (partition by an, valor order by rn) k
               from _bol where motivo is null and dp is not null and dp < dc and dc - dp <= 10),
       t as (select t.id, mgf__norm(coalesce(t.associado, t.cliente)) an, t.valor_recebido v, t.recebimento, t.conta_codigo,
                    row_number() over (partition by mgf__norm(coalesce(t.associado, t.cliente)), t.valor_recebido order by t.recebimento desc, t.id) k
               from titulos_receber t
              where t.empresa_id = p_empresa and t.status = 'Recebido' and t.origem in ('mgf','sga')
                and t.recebimento between p_ini - 10 and p_ini - 1
                and (t.conta_codigo like '1.1.%' or t.conta_codigo in ('2.1.06','2.1.99')))
  select b.rn, t.id, t.recebimento, t.conta_codigo, t.v
    from b join t on t.an = b.an and t.v = b.valor and t.k = b.k and t.recebimento between b.dp and b.dc - 1;
  update _bol b set gemeo = g.id, gemeo_data = g.recebimento, conta = g.conta_codigo from _gem g where g.rn = b.rn;

  -- o que é substituído no período
  create temp table _subst on commit drop as
  select t.id, t.origem, t.valor_recebido v, t.conc_grupo from titulos_receber t
   where t.empresa_id = p_empresa and t.status = 'Recebido' and t.recebimento between p_ini and p_fim and t.conta_codigo like '1.1.%'
     and (t.origem in ('mgf','sga')
          or (t.origem = 'conciliacao' and v_conta is not null
              and t.conc_grupo in (select l.grupo from extrato_lancamentos l where l.conta_bancaria_id = v_conta and l.grupo is not null)));

  -- entradas de boleto do extrato (Hinova Pay), por dia
  create temp table _ext on commit drop as
  select l.data, l.id, l.valor, l.status, l.grupo, l.vinculo from extrato_lancamentos l
   where v_conta is not null and l.conta_bancaria_id = v_conta and l.data between p_ini and p_fim and l.valor > 0
     and l.historico ~* 'BOLETO';

  res := jsonb_build_object('simulado', p_simular, 'periodo', jsonb_build_array(p_ini, p_fim), 'conta_hinova', v_conta is not null,
    'linhas', (select count(*) from _bol where motivo is null),
    'valor', (select coalesce(sum(valor),0) from _bol where motivo is null),
    'tarifa', (select coalesce(sum(tarifa),0) from _bol where motivo is null),
    'sem_cooperativa', (select count(*) from _bol where motivo is null and coop is null),
    'ignoradas', (select coalesce(jsonb_agg(jsonb_build_object('linha', coalesce(linha, rn::text), 'motivo', motivo, 'associado', assoc, 'valor', valor) order by rn),'[]') from _bol where motivo is not null),
    'gemeos', (select jsonb_build_object('qtd', count(*), 'valor', coalesce(sum(v),0),
                 'por_data', coalesce((select jsonb_agg(jsonb_build_object('data', recebimento, 'qtd', q, 'valor', s) order by recebimento)
                                        from (select recebimento, count(*) q, sum(v) s from _gem group by recebimento) z),'[]')) from _gem),
    'substituir', (select jsonb_build_object('qtd', count(*), 'valor', coalesce(sum(v),0),
                     'mgf', count(*) filter (where origem = 'mgf'), 'sga', count(*) filter (where origem = 'sga'),
                     'conciliacao', count(*) filter (where origem = 'conciliacao')) from _subst),
    'por_dia', (select coalesce(jsonb_agg(jsonb_build_object('data', dd.d, 'qtd', coalesce(b.q,0), 'relatorio', coalesce(b.v,0),
                       'extrato', coalesce(e.v,0), 'diferenca', coalesce(b.v,0) - coalesce(e.v,0),
                       'tarifa_relatorio', coalesce(b.t,0), 'tarifa_extrato', coalesce(tx.v,0),
                       'bate', abs(coalesce(b.v,0) - coalesce(e.v,0)) < 0.005 and coalesce(e.n,0) > 0) order by dd.d),'[]')
                  from (select dc d from _bol where motivo is null union select data from _ext) dd
                  left join (select dc, count(*) q, sum(valor) v, sum(tarifa) t from _bol where motivo is null group by dc) b on b.dc = dd.d
                  left join (select data, count(*) n, sum(valor) v from _ext group by data) e on e.data = dd.d
                  left join (select l.data, -sum(l.valor) v from extrato_lancamentos l
                              where v_conta is not null and l.conta_bancaria_id = v_conta and l.data between p_ini and p_fim
                                and l.valor < 0 and l.historico ~* 'TARIFA' group by l.data) tx on tx.data = dd.d));
  if p_simular then return res; end if;

  insert into importacoes(empresa_id, arquivo, abas, novos, atualizados, rejeitados, pendencias, status, usuario_id)
  values (p_empresa, coalesce(nullif(p_arquivo,''),'relatórios SGA + MGF'), 'Boletos SGA + MGF (data de crédito) '||to_char(p_ini,'DD/MM/YYYY')||'–'||to_char(p_fim,'DD/MM/YYYY'),
          (select count(*) from _bol where motivo is null), 0, (select count(*) from _bol where motivo is not null),
          (select count(*) from _bol where motivo is null and coop is null), 'concluida', auth.uid())
  returning id into v_imp;

  insert into backup.bkp_titulos_receber_sga(importacao_id, linha)
  select v_imp, to_jsonb(t) from titulos_receber t where t.id in (select id from _subst union select id from _gem);

  -- solta os vínculos de recebimento do extrato de boletos no período (serão refeitos abaixo)
  for g in select distinct grupo from _ext where grupo is not null and vinculo = 'recebimento'
                and not exists (select 1 from extrato_lancamentos x where x.grupo = _ext.grupo and (x.valor <= 0 or x.historico !~* 'BOLETO'))
  loop
    delete from titulos_receber where conc_grupo = g and origem = 'conciliacao';
    update titulos_receber set conc_grupo = null where conc_grupo = g;
    update extrato_lancamentos set status = 'pendente', grupo = null, vinculo = null, conciliado_em = null, conciliado_por = null, observacao = null where grupo = g;
  end loop;

  delete from titulos_receber where id in (select id from _subst);
  get diagnostics n_subst = row_count;
  delete from titulos_receber where id in (select id from _gem);
  get diagnostics n_gem = row_count;

  insert into titulos_receber (empresa_id, cliente, descricao, documento, conta_codigo, vencimento, recebimento, competencia,
         valor_previsto, valor_recebido, status, origem, cooperativa, cooperativa_sga, placa, associado, voluntario, nosso_numero, observacao, importacao_id)
  select p_empresa, assoc, 'Boleto'||coalesce(' parcela '||parcela,''), 'BOL '||coalesce(nn, left(v_imp::text,8)||' · '||coalesce(linha, rn::text)),
         conta, coalesce(venc, dc), dc, to_char(dc,'MM/YYYY'), valor, valor, 'Recebido', 'sga', coop, coop, placa, assoc, vol, nn,
         concat_ws(' | ', 'Relatórios SGA + MGF ('||coalesce(nullif(p_arquivo,''),'arquivos')||')',
                   'matrícula '||matricula, case when placas is distinct from placa then 'placas: '||placas end,
                   'pago em '||to_char(dp,'DD/MM/YYYY'), case when tarifa > 0 then 'tarifa '||to_char(tarifa,'FM999G990D00') end,
                   case when gemeo is not null then 'substitui o lançamento de '||to_char(gemeo_data,'DD/MM/YYYY')||' (carga MGF)' end), v_imp
    from _bol where motivo is null;
  get diagnostics n_ins = row_count;

  -- concilia os dias que batem
  for d in select dc, sum(valor) v from _bol where motivo is null group by dc order by dc loop
    select array_agg(l.id) into v_ids from extrato_lancamentos l
     where v_conta is not null and l.conta_bancaria_id = v_conta and l.data = d.dc and l.valor > 0 and l.historico ~* 'BOLETO'
       and l.status = 'pendente' and l.grupo is null;
    if v_ids is not null and abs((select sum(valor) from extrato_lancamentos where id = any(v_ids)) - d.v) < 0.005 then
      g := conc__grupo(p_empresa, v_ids, '{}', 'recebimento', true);
      update extrato_lancamentos set observacao = 'Boletos SGA + MGF conciliados automaticamente' where grupo = g;
      update titulos_receber set conc_grupo = g where importacao_id = v_imp and recebimento = d.dc;
      n_conc := n_conc + 1;
    end if;
  end loop;

  insert into logs(empresa_id, usuario_id, acao, detalhe)
  values (p_empresa, auth.uid(), 'Receitas — boletos SGA + MGF', n_ins||' receita(s) importada(s), '||n_subst||' substituída(s), '||n_gem||' gêmeo(s) de antes do período removido(s), '||n_conc||' dia(s) conciliado(s), período '||to_char(p_ini,'DD/MM/YYYY')||'–'||to_char(p_fim,'DD/MM/YYYY'));
  return res || jsonb_build_object('importacao_id', v_imp, 'inseridas', n_ins, 'substituidas', n_subst, 'gemeos_removidos', n_gem, 'dias_conciliados', n_conc);
end $function$;

revoke all on function public.receber_importar_boletos(uuid, text, date, date, jsonb, boolean) from public, anon;
grant execute on function public.receber_importar_boletos(uuid, text, date, date, jsonb, boolean) to authenticated;
