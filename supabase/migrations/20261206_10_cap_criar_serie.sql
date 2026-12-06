-- ===== Contas a Pagar: transformar um lançamento solto em repetição =====
-- O título vira a parcela 1 de uma série nova. Para cada ocorrência seguinte:
--  * se já existe um lançamento solto do mesmo fornecedor perto da data
--    (até ±10 dias, sem série, não cancelado), ele é VINCULADO à série
--    (nada é duplicado e os dados dele — vencimento, valor, NF, pagamentos — ficam);
--  * se não existe, a parcela é CRIADA copiando os dados do título de origem.
-- p_simular = true só devolve o plano (nada é gravado), para a tela mostrar antes.
-- p_nao_vincular: lançamentos soltos que o usuário desmarcou (ficam como estão
-- e a parcela daquela data é criada).
create or replace function public.pagar_criar_serie(p_titulo uuid, p_periodicidade text, p_intervalo int default null,
  p_quantidade int default null, p_data_fim date default null, p_simular boolean default true, p_nao_vincular uuid[] default '{}')
returns jsonb language plpgsql security definer set search_path to 'public' as $$
declare
  o titulos_pagar%rowtype; v_n int; v_i int; v_dt date; v_cp date; v_serie uuid; v_match record;
  v_usados uuid[] := '{}'; v_plano jsonb := '[]'; v_new uuid; v_comp0 date;
begin
  select * into o from titulos_pagar where id = p_titulo for update;
  if not found or not o.controle_pagamentos then raise exception 'Título não encontrado no Contas a Pagar.'; end if;
  if not pagar_pode_operar(o.empresa_id) then raise exception 'Sem permissão para operar o Contas a Pagar.'; end if;
  if o.status = 'Cancelado' then raise exception 'Título cancelado.'; end if;
  if o.serie_id is not null then raise exception 'Este lançamento já faz parte de uma repetição.'; end if;
  if p_periodicidade not in ('semanal','quinzenal','mensal','anual','personalizada') then raise exception 'Periodicidade inválida.'; end if;
  if p_periodicidade = 'personalizada' and coalesce(p_intervalo,0) <= 0 then raise exception 'Informe o intervalo em dias.'; end if;
  if p_quantidade is null and p_data_fim is null then raise exception 'Informe a quantidade de lançamentos ou a data final.'; end if;
  if p_quantidade is not null and p_quantidade < 2 then raise exception 'A repetição precisa de pelo menos 2 lançamentos.'; end if;
  v_n := least(coalesce(p_quantidade, 120), 120);
  v_comp0 := coalesce(o.competencia_data, date_trunc('month', o.vencimento)::date);
  v_usados := array[o.id];

  if not p_simular then
    insert into pagar_series(empresa_id, periodicidade, intervalo_dias, data_inicio, data_fim, quantidade)
    values (o.empresa_id, p_periodicidade, p_intervalo, o.vencimento, p_data_fim, p_quantidade) returning id into v_serie;
    perform set_config('nexa.interno','1',true);
    update titulos_pagar set serie_id = v_serie, parcela_num = 1, recorrente = true, updated_by = auth.uid() where id = o.id;
  end if;
  v_plano := v_plano || jsonb_build_object('parcela',1,'acao','origem','id',o.id,'vencimento',o.vencimento,'valor',o.valor_previsto,'status',o.status);

  for v_i in 1..v_n-1 loop
    v_dt := case p_periodicidade
              when 'semanal' then o.vencimento + 7*v_i
              when 'quinzenal' then o.vencimento + 15*v_i
              when 'anual' then (o.vencimento + make_interval(years => v_i))::date
              when 'personalizada' then o.vencimento + p_intervalo * v_i
              else (o.vencimento + make_interval(months => v_i))::date end;
    exit when p_data_fim is not null and v_dt > p_data_fim;
    v_cp := case when p_periodicidade = 'mensal' then (v_comp0 + make_interval(months => v_i))::date
                 when p_periodicidade = 'anual' then (v_comp0 + make_interval(years => v_i))::date
                 else date_trunc('month', v_comp0 + (v_dt - o.vencimento))::date end;
    -- lançamento solto do mesmo fornecedor perto da data (o mais próximo; mesma categoria primeiro)
    select t.id, t.vencimento, t.valor_previsto, t.status, t.conta_codigo into v_match
      from titulos_pagar t
     where t.empresa_id = o.empresa_id and t.controle_pagamentos and t.serie_id is null and t.status <> 'Cancelado'
       and t.fornecedor_id is not distinct from o.fornecedor_id and upper(trim(t.fornecedor)) = upper(trim(o.fornecedor))
       and abs(t.vencimento - v_dt) <= 10 and not (t.id = any(v_usados)) and not (t.id = any(coalesce(p_nao_vincular,'{}')))
     order by (t.conta_codigo = o.conta_codigo) desc, abs(t.vencimento - v_dt), t.vencimento limit 1;
    if v_match.id is not null then
      v_usados := v_usados || v_match.id;
      v_plano := v_plano || jsonb_build_object('parcela',v_i+1,'acao','vincular','id',v_match.id,'vencimento',v_match.vencimento,
                   'valor',v_match.valor_previsto,'status',v_match.status,'conta_codigo',v_match.conta_codigo,'data_prevista',v_dt);
      if not p_simular then
        update titulos_pagar set serie_id = v_serie, parcela_num = v_i+1, recorrente = true, updated_by = auth.uid() where id = v_match.id;
      end if;
    else
      v_plano := v_plano || jsonb_build_object('parcela',v_i+1,'acao','criar','vencimento',v_dt,'valor',o.valor_previsto);
      if not p_simular then
        insert into titulos_pagar(empresa_id, controle_pagamentos, origem, fornecedor, fornecedor_id, descricao, conta_codigo,
          departamento_id, centro, competencia, competencia_data, vencimento, valor_previsto, valor_pago, juros, multa, desconto,
          status, recorrente, documento, placa, cooperativa, cooperativa_rateio, rateio, voluntario, associado, responsavel,
          doc_situacao, observacao, etapa, banco, conta_bancaria_id, serie_id, parcela_num, created_by, updated_by)
        values (o.empresa_id, true, 'manual', o.fornecedor, o.fornecedor_id, o.descricao, o.conta_codigo,
          o.departamento_id, o.centro, to_char(v_cp,'MM/YYYY'), v_cp, v_dt, o.valor_previsto, 0, 0, 0, 0,
          'Em aberto', true, 'CP:'||gen_random_uuid()::text, o.placa, o.cooperativa, o.cooperativa_rateio, o.rateio, o.voluntario, o.associado, o.responsavel,
          'Pendente', o.observacao, case when o.etapa = 'Liberado p/ pagamento' then null else o.etapa end, o.banco, o.conta_bancaria_id,
          v_serie, v_i+1, auth.uid(), auth.uid())
        returning id into v_new;
      end if;
    end if;
  end loop;

  if not p_simular then
    update titulos_pagar set parcela_total = jsonb_array_length(v_plano) where serie_id = v_serie;
    perform set_config('nexa.interno','0',true);
  end if;
  return jsonb_build_object('ok', true, 'simulado', p_simular, 'serie_id', v_serie, 'plano', v_plano);
end $$;
revoke all on function public.pagar_criar_serie(uuid,text,int,int,date,boolean,uuid[]) from public, anon;
grant execute on function public.pagar_criar_serie(uuid,text,int,int,date,boolean,uuid[]) to authenticated;
