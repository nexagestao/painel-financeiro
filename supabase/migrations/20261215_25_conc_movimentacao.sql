-- Movimentação da Conta (conciliação no modelo Omie)
-- 1) conc_classificar: categorizar linha(s) do extrato cria o lançamento já pago/recebido e conciliado
--    - saída  → despesa antiga (titulos_pagar, controle_pagamentos=false, origem 'conciliacao') + vínculo 'pagamento'
--    - entrada → receita recebida (titulos_receber, origem 'conciliacao') + vínculo 'recebimento' → entra na DRE
--    Data e valor vêm SEMPRE do extrato. Não cria receita em dia que já tem receitas do relatório (MGF/SGA).
-- 2) conc_desfazer_grupo: desfazer apaga o que a conciliação criou (origem 'conciliacao') e solta o resto.
-- 3) receber_importar_sga: relatório do SGA por DATA DE CRÉDITO no banco. Substitui, no período, as receitas
--    de associados (1.1.x) vindas de MGF, SGA anterior ou da conciliação; devolve o comparativo por dia
--    (SGA × entradas do extrato).

alter table public.titulos_receber add column if not exists conc_grupo uuid;
create index if not exists titulos_receber_conc_grupo_idx on public.titulos_receber(conc_grupo) where conc_grupo is not null;

create table if not exists backup.bkp_titulos_receber_sga (
  copiado_em timestamptz not null default now(),
  importacao_id uuid,
  linha jsonb not null
);

create or replace function public.conc__num_doc(h text) returns text language sql immutable as $$
  select coalesce(substring(h from '(?i)fatura nr\.?\s*([0-9]+)'), substring(h from '-\s*([0-9]{4,})\s*$'))
$$;

create or replace function public.conc_classificar(p_empresa uuid, p_itens jsonb)
returns jsonb language plpgsql security definer set search_path to 'public' as $function$
declare it jsonb; i int := 0; n int := 0; recus jsonb := '[]';
  v_linhas uuid[]; v_tipo text; v_conta text; v_nome text; v_coop text; v_placa text; v_assoc text;
  n_l int; v_soma numeric; v_contas int; v_conta_banco uuid; v_pos int; v_neg int; v_dias int; v_data date;
  v_cls text; v_tp text; v_hist text; v_id uuid; g uuid;
begin
  if not pagar_pode_operar(p_empresa) then raise exception 'Sem permissão para conciliar.'; end if;
  if jsonb_typeof(p_itens) <> 'array' or jsonb_array_length(p_itens) = 0 then raise exception 'Nada para conciliar.'; end if;
  for it in select * from jsonb_array_elements(p_itens) loop
    i := i + 1;
    begin
      v_linhas := array(select jsonb_array_elements_text(coalesce(it->'linhas','[]'))::uuid);
      v_tipo  := it->>'tipo';
      v_conta := nullif(trim(it->>'conta'),'');
      v_nome  := nullif(trim(it->>'nome'),'');
      v_placa := nullif(upper(regexp_replace(coalesce(it->>'placa',''),'[^A-Za-z0-9]','','g')),'');
      v_assoc := nullif(trim(it->>'associado'),'');
      v_coop  := nullif(trim(it->>'cooperativa'),'');
      if v_tipo not in ('despesa','receita') then raise exception 'Tipo inválido (despesa ou receita).'; end if;
      if cardinality(v_linhas) = 0 then raise exception 'Escolha a linha do extrato.'; end if;
      if v_conta is null then raise exception 'Escolha a categoria.'; end if;
      select tipo, classificacao into v_tp, v_cls from plano_contas where empresa_id = p_empresa and codigo = v_conta and ativa;
      if v_tp is null then raise exception 'Categoria % não existe no plano de contas.', v_conta; end if;
      if v_tp <> 'A' then raise exception 'Categoria % é sintética: escolha uma analítica.', v_conta; end if;

      select count(*), count(distinct conta_bancaria_id), coalesce(sum(valor),0), min(conta_bancaria_id::text)::uuid,
             count(*) filter (where valor > 0), count(*) filter (where valor < 0), max(data) - min(data), min(data),
             string_agg(historico, ' | ' order by ordem, id)
        into n_l, v_contas, v_soma, v_conta_banco, v_pos, v_neg, v_dias, v_data, v_hist
        from extrato_lancamentos where id = any(v_linhas) and empresa_id = p_empresa;
      if n_l <> cardinality(v_linhas) then raise exception 'Linha do extrato não encontrada.'; end if;
      if exists (select 1 from extrato_lancamentos where id = any(v_linhas) and (status <> 'pendente' or grupo is not null)) then
        raise exception 'Linha do extrato já tratada.'; end if;
      if v_contas > 1 or v_dias > 0 then raise exception 'Agrupe só linhas da mesma conta e do mesmo dia.'; end if;
      if v_data > current_date then raise exception 'Data futura no extrato.'; end if;

      if v_placa is not null and v_coop is null then
        select cooperativa into v_coop from placas where empresa_id = p_empresa and placa = v_placa limit 1;
      end if;

      if v_tipo = 'despesa' then
        if v_pos > 0 then raise exception 'Despesa só com saídas do extrato.'; end if;
        if v_cls ilike 'receita%' then raise exception 'Saída não pode ir para categoria de receita (%).', v_conta; end if;
        perform set_config('nexa.interno','1',true);
        insert into titulos_pagar (empresa_id, fornecedor, descricao, documento, conta_codigo, vencimento, pagamento,
               competencia, competencia_data, valor_previsto, valor_pago, status, controle_pagamentos, origem,
               cooperativa, placa, associado, observacao, created_by, updated_by)
        values (p_empresa, coalesce(v_nome, '(sem fornecedor)'), coalesce(nullif(trim(it->>'descricao'),''), v_hist),
               'EXTRATO '||to_char(v_data,'DD/MM/YYYY'), v_conta, v_data, v_data,
               to_char(v_data,'MM/YYYY'), date_trunc('month', v_data)::date, -v_soma, -v_soma, 'Pago', false, 'conciliacao',
               v_coop, v_placa, v_assoc,
               concat_ws(E'\n', nullif(trim(it->>'observacao'),''), 'Gerado pela conciliação do extrato: '||v_hist), auth.uid(), auth.uid())
        returning id into v_id;
        perform set_config('nexa.interno','0',true);
        perform conc__grupo(p_empresa, v_linhas, array[v_id], 'pagamento', false);
      else
        if v_neg > 0 then raise exception 'Receita só com entradas do extrato.'; end if;
        if v_cls not ilike 'receita%' then raise exception 'Entrada precisa de categoria de receita (1.x); % não é.', v_conta; end if;
        if exists (select 1 from titulos_receber where empresa_id = p_empresa and status = 'Recebido' and recebimento = v_data
                     and origem in ('mgf','sga') and conta_codigo like '1.1.%') and v_conta like '1.1.%' then
          raise exception 'O dia % já tem receitas do relatório (MGF/SGA): use "Conferir" para não duplicar na DRE.', to_char(v_data,'DD/MM/YYYY');
        end if;
        g := conc__grupo(p_empresa, v_linhas, '{}'::uuid[], 'recebimento', false);
        insert into titulos_receber (empresa_id, cliente, descricao, documento, conta_codigo, vencimento, recebimento,
               competencia, valor_previsto, valor_recebido, status, origem, cooperativa, placa, associado, nosso_numero,
               observacao, conc_grupo)
        values (p_empresa, coalesce(v_nome, '(sem nome)'), coalesce(nullif(trim(it->>'descricao'),''), v_hist),
               'EXTRATO '||to_char(v_data,'DD/MM/YYYY'), v_conta, v_data, v_data, to_char(v_data,'MM/YYYY'),
               v_soma, v_soma, 'Recebido', 'conciliacao', v_coop, v_placa, v_assoc,
               case when n_l = 1 then conc__num_doc(v_hist) end,
               concat_ws(E'\n', nullif(trim(it->>'observacao'),''), 'Gerado pela conciliação do extrato: '||v_hist), g);
      end if;
      n := n + 1;
    exception when others then
      recus := recus || jsonb_build_object('item', i, 'motivo', sqlerrm);
    end;
  end loop;
  if n > 0 then
    insert into logs(empresa_id, usuario_id, acao, detalhe)
    values (p_empresa, auth.uid(), 'Conciliação — categorização', n||' lançamento(s) categorizado(s) pelo extrato');
  end if;
  return jsonb_build_object('ok', true, 'criados', n, 'recusados', recus);
end $function$;

create or replace function public.conc_desfazer_grupo(p_grupo uuid)
returns jsonb language plpgsql security definer set search_path to 'public' as $function$
declare v_emp uuid; n_p int; n_r int;
begin
  select empresa_id into v_emp from extrato_lancamentos where grupo = p_grupo limit 1;
  if v_emp is null then raise exception 'Vínculo não encontrado.'; end if;
  if not pagar_pode_operar(v_emp) then raise exception 'Sem permissão para conciliar.'; end if;
  perform set_config('nexa.interno','1',true);
  delete from titulos_pagar where conc_grupo = p_grupo and not controle_pagamentos and origem = 'conciliacao';
  get diagnostics n_p = row_count;
  update titulos_pagar set conc_grupo = null, conta_bancaria_id = null where conc_grupo = p_grupo and not controle_pagamentos;
  perform set_config('nexa.interno','0',true);
  delete from titulos_receber where conc_grupo = p_grupo and origem = 'conciliacao';
  get diagnostics n_r = row_count;
  update titulos_receber set conc_grupo = null where conc_grupo = p_grupo;
  update extrato_lancamentos set status = 'pendente', grupo = null, vinculo = null, conciliado_em = null, conciliado_por = null, observacao = null
   where grupo = p_grupo;
  return jsonb_build_object('ok', true, 'despesas_removidas', n_p, 'receitas_removidas', n_r);
end $function$;

-- Relatório do SGA (data de crédito no banco). Cada linha de p_linhas:
-- {data_credito, valor, associado, placa, cooperativa, nosso_numero, vencimento, descricao, conta, linha}
create or replace function public.receber_importar_sga(p_empresa uuid, p_arquivo text, p_ini date, p_fim date, p_linhas jsonb, p_simular boolean default true)
returns jsonb language plpgsql security definer set search_path to 'public' as $function$
declare v_imp uuid; res jsonb; n_subst int; n_ins int;
begin
  if not pagar_pode_operar(p_empresa) then raise exception 'Sem permissão para importar.'; end if;
  if p_ini is null or p_fim is null or p_fim < p_ini then raise exception 'Informe o período (início e fim).'; end if;
  if p_fim > current_date then raise exception 'O período não pode passar de hoje.'; end if;
  if jsonb_typeof(p_linhas) <> 'array' or jsonb_array_length(p_linhas) = 0 then raise exception 'Arquivo sem linhas.'; end if;

  drop table if exists _sga;
  create temp table _sga on commit drop as
  select nullif(j->>'data_credito','')::date dc, nullif(j->>'vencimento','')::date venc,
         round(nullif(j->>'valor','')::numeric, 2) valor,
         coalesce(nullif(trim(j->>'associado'),''), '(sem nome)') assoc,
         nullif(upper(regexp_replace(coalesce(j->>'placa',''),'[^A-Za-z0-9]','','g')),'') placa,
         nullif(trim(j->>'cooperativa'),'') coop, nullif(trim(j->>'nosso_numero'),'') nn,
         nullif(trim(j->>'descricao'),'') descr, coalesce(nullif(trim(j->>'conta'),''), '1.1.01') conta,
         j->>'linha' linha, row_number() over () rn
    from jsonb_array_elements(p_linhas) j;
  alter table _sga add column motivo text;
  update _sga set motivo = 'sem data de crédito' where dc is null;
  update _sga set motivo = 'fora do período' where motivo is null and dc not between p_ini and p_fim;
  update _sga set motivo = 'sem valor' where motivo is null and coalesce(valor,0) <= 0;
  update _sga s set motivo = 'categoria '||s.conta||' inexistente' where motivo is null
     and not exists (select 1 from plano_contas p where p.empresa_id = p_empresa and p.codigo = s.conta and p.tipo = 'A' and p.classificacao ilike 'receita%');
  update _sga s set coop = (select p.cooperativa from placas p where p.empresa_id = p_empresa and p.placa = s.placa limit 1)
   where motivo is null and coop is null and placa is not null;

  res := jsonb_build_object('simulado', p_simular, 'periodo', jsonb_build_array(p_ini, p_fim),
    'linhas', (select count(*) from _sga where motivo is null),
    'valor', (select coalesce(sum(valor),0) from _sga where motivo is null),
    'sem_cooperativa', (select count(*) from _sga where motivo is null and coop is null),
    'ignoradas', (select coalesce(jsonb_agg(jsonb_build_object('linha', coalesce(linha, rn::text), 'motivo', motivo, 'associado', assoc, 'valor', valor) order by rn),'[]') from _sga where motivo is not null),
    'substituir', (select jsonb_build_object('qtd', count(*), 'valor', coalesce(sum(valor_recebido),0),
                     'mgf', count(*) filter (where origem = 'mgf'), 'sga', count(*) filter (where origem = 'sga'),
                     'conciliacao', count(*) filter (where origem = 'conciliacao'))
                     from titulos_receber t where t.empresa_id = p_empresa and t.status = 'Recebido' and t.recebimento between p_ini and p_fim
                              and t.origem in ('mgf','sga','conciliacao') and t.conta_codigo like '1.1.%'),
    'outras_no_periodo', (select count(*) from titulos_receber t where t.empresa_id = p_empresa and t.status = 'Recebido'
                             and t.recebimento between p_ini and p_fim and coalesce(t.origem,'') not in ('mgf','sga','conciliacao')),
    'por_dia', (select coalesce(jsonb_agg(jsonb_build_object('data', d, 'sga', coalesce(s.v,0), 'extrato', coalesce(e.v,0),
                       'diferenca', coalesce(s.v,0) - coalesce(e.v,0)) order by d),'[]')
                  from (select dc d from _sga where motivo is null union
                        select data from extrato_lancamentos l join contas_bancarias c on c.id = l.conta_bancaria_id
                         where l.empresa_id = p_empresa and l.valor > 0 and l.data between p_ini and p_fim and c.tipo <> 'adiantamento'
                           and coalesce(l.vinculo,'') not in ('transferencia','estorno','aplicacao')) dd
                  left join (select dc, sum(valor) v from _sga where motivo is null group by dc) s on s.dc = dd.d
                  left join (select l.data, sum(l.valor) v from extrato_lancamentos l join contas_bancarias c on c.id = l.conta_bancaria_id
                              where l.empresa_id = p_empresa and l.valor > 0 and l.data between p_ini and p_fim and c.tipo <> 'adiantamento'
                                and coalesce(l.vinculo,'') not in ('transferencia','estorno','aplicacao')
                                and not exists (select 1 from titulos_receber r where r.conc_grupo = l.grupo and r.conta_codigo not like '1.1.%')
                              group by l.data) e on e.data = dd.d));
  if p_simular then return res; end if;

  insert into importacoes(empresa_id, arquivo, abas, novos, atualizados, rejeitados, pendencias, status, usuario_id)
  values (p_empresa, coalesce(nullif(p_arquivo,''),'relatório SGA'), 'Relatório SGA (data de crédito) '||to_char(p_ini,'DD/MM/YYYY')||'–'||to_char(p_fim,'DD/MM/YYYY'),
          (select count(*) from _sga where motivo is null), 0, (select count(*) from _sga where motivo is not null),
          (select count(*) from _sga where motivo is null and coop is null), 'concluida', auth.uid())
  returning id into v_imp;

  insert into backup.bkp_titulos_receber_sga(importacao_id, linha)
  select v_imp, to_jsonb(t) from titulos_receber t
   where t.empresa_id = p_empresa and t.status = 'Recebido' and t.recebimento between p_ini and p_fim
     and t.origem in ('mgf','sga','conciliacao') and t.conta_codigo like '1.1.%';
  delete from titulos_receber t
   where t.empresa_id = p_empresa and t.status = 'Recebido' and t.recebimento between p_ini and p_fim
     and t.origem in ('mgf','sga','conciliacao') and t.conta_codigo like '1.1.%';
  get diagnostics n_subst = row_count;
  insert into titulos_receber (empresa_id, cliente, descricao, documento, conta_codigo, vencimento, recebimento, competencia,
         valor_previsto, valor_recebido, status, origem, cooperativa, placa, associado, nosso_numero, observacao, importacao_id)
  select p_empresa, assoc, descr, 'SGA '||left(v_imp::text,8)||' · '||coalesce(linha, rn::text), conta, coalesce(venc, dc), dc,
         to_char(dc,'MM/YYYY'), valor, valor, 'Recebido', 'sga', coop, placa, assoc, nn,
         'Importado do relatório SGA ('||coalesce(nullif(p_arquivo,''),'arquivo')||coalesce(', linha '||linha,'')||')', v_imp
    from _sga where motivo is null;
  get diagnostics n_ins = row_count;
  insert into logs(empresa_id, usuario_id, acao, detalhe)
  values (p_empresa, auth.uid(), 'Receitas — relatório SGA', n_ins||' receita(s) importada(s), '||n_subst||' substituída(s), período '||to_char(p_ini,'DD/MM/YYYY')||'–'||to_char(p_fim,'DD/MM/YYYY'));
  return res || jsonb_build_object('importacao_id', v_imp, 'inseridas', n_ins, 'substituidas', n_subst);
end $function$;

revoke all on function public.conc_classificar(uuid, jsonb) from public, anon;
revoke all on function public.receber_importar_sga(uuid, text, date, date, jsonb, boolean) from public, anon;
grant execute on function public.conc_classificar(uuid, jsonb) to authenticated;
grant execute on function public.receber_importar_sga(uuid, text, date, date, jsonb, boolean) to authenticated;
