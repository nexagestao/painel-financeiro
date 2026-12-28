-- Editar uma repetição já criada (pedido da Gabi, 28/12/2026): a partir de uma parcela em aberto,
-- muda a frequência, o vencimento (dia) dela e das seguintes, e a quantidade/data final da repetição.
-- Parcelas pagas, com pagamento parcial ou em borderô nunca mudam. Faltando parcelas, cria cópias da
-- parcela escolhida; sobrando, cancela as excedentes (motivo "Repetição encurtada").
-- p_quantidade = total de parcelas da repetição (contando as anteriores à escolhida).
create or replace function public.pagar_serie_editar(p_titulo uuid, p_periodicidade text, p_intervalo int default null,
  p_vencimento date default null, p_quantidade int default null, p_data_fim date default null, p_simular boolean default true)
 returns jsonb language plpgsql security definer set search_path to 'public'
as $function$
declare
  o titulos_pagar%rowtype; v_antes int; v_tail uuid[]; v_resto int; v_ini date; v_dt date; v_cp date; v_k int;
  v_plano jsonb := '[]'; v_new uuid; v_off int; v_trava text;
begin
  select * into o from titulos_pagar where id = p_titulo for update;
  if not found or not o.controle_pagamentos then raise exception 'Título não encontrado no Contas a Pagar.'; end if;
  if not pagar_pode_operar(o.empresa_id) then raise exception 'Sem permissão para operar o Contas a Pagar.'; end if;
  if o.serie_id is null then raise exception 'Este lançamento não faz parte de uma repetição.'; end if;
  if o.status = 'Cancelado' then raise exception 'Parcela cancelada.'; end if;
  if p_periodicidade not in ('semanal','quinzenal','mensal','anual','personalizada') then raise exception 'Periodicidade inválida.'; end if;
  if p_periodicidade = 'personalizada' and coalesce(p_intervalo,0) <= 0 then raise exception 'Informe o intervalo em dias.'; end if;
  if p_quantidade is null and p_data_fim is null then raise exception 'Informe a quantidade de parcelas ou a data final.'; end if;

  select count(*) into v_antes from titulos_pagar
   where serie_id = o.serie_id and status <> 'Cancelado' and coalesce(parcela_num,0) < coalesce(o.parcela_num,0);
  select array_agg(id order by parcela_num, vencimento) into v_tail from titulos_pagar
   where serie_id = o.serie_id and status <> 'Cancelado' and coalesce(parcela_num,0) >= coalesce(o.parcela_num,0);

  select string_agg(lpad(coalesce(t.parcela_num,0)::text,3,'0'), ', ' order by t.parcela_num) into v_trava
    from titulos_pagar t where t.id = any(v_tail)
     and (t.status <> 'Em aberto' or exists (select 1 from pagar_pagamentos g where g.titulo_id = t.id and not g.estornado)
          or exists (select 1 from bordero_itens b where b.titulo_pagar_id = t.id));
  if v_trava is not null then
    raise exception 'Parcela(s) % já paga(s), com pagamento ou em borderô: edite a partir da parcela seguinte.', v_trava;
  end if;

  v_ini := coalesce(p_vencimento, o.vencimento);
  v_off := (extract(year from coalesce(o.competencia_data, date_trunc('month',o.vencimento)::date))*12 + extract(month from coalesce(o.competencia_data, date_trunc('month',o.vencimento)::date)))
         - (extract(year from o.vencimento)*12 + extract(month from o.vencimento));
  v_resto := case when p_quantidade is not null then p_quantidade - v_antes else 120 end;
  if v_resto < 1 then raise exception 'A repetição já tem % parcela(s) antes desta: o total precisa ser maior.', v_antes; end if;
  v_resto := least(v_resto, 120);

  if not p_simular then perform set_config('nexa.interno','1',true); end if;
  v_k := 0;
  while v_k < v_resto loop
    v_dt := case p_periodicidade
              when 'semanal' then v_ini + 7*v_k
              when 'quinzenal' then v_ini + 15*v_k
              when 'anual' then (v_ini + make_interval(years => v_k))::date
              when 'personalizada' then v_ini + p_intervalo * v_k
              else (v_ini + make_interval(months => v_k))::date end;
    exit when p_data_fim is not null and v_dt > p_data_fim;
    v_cp := (date_trunc('month', v_dt) + make_interval(months => v_off))::date;
    if v_k < coalesce(array_length(v_tail,1),0) then
      v_plano := v_plano || jsonb_build_object('parcela', v_antes+v_k+1, 'acao','alterar', 'id', v_tail[v_k+1],
        'de', (select vencimento from titulos_pagar where id = v_tail[v_k+1]), 'vencimento', v_dt);
      if not p_simular then
        update titulos_pagar set vencimento = v_dt, competencia_data = v_cp, competencia = to_char(v_cp,'MM/YYYY'),
               parcela_num = v_antes+v_k+1, updated_by = auth.uid() where id = v_tail[v_k+1];
      end if;
    else
      v_plano := v_plano || jsonb_build_object('parcela', v_antes+v_k+1, 'acao','criar', 'vencimento', v_dt, 'valor', o.valor_previsto);
      if not p_simular then
        insert into titulos_pagar(empresa_id, controle_pagamentos, origem, fornecedor, fornecedor_id, descricao, conta_codigo,
          departamento_id, centro, competencia, competencia_data, vencimento, valor_previsto, valor_pago, juros, multa, desconto,
          status, recorrente, documento, placa, cooperativa, cooperativa_rateio, rateio, rateio_categorias, rateio_pendente, voluntario, associado, responsavel,
          doc_situacao, observacao, etapa, banco, conta_bancaria_id, serie_id, parcela_num, created_by, updated_by)
        values (o.empresa_id, true, 'manual', o.fornecedor, o.fornecedor_id, o.descricao, o.conta_codigo,
          o.departamento_id, o.centro, to_char(v_cp,'MM/YYYY'), v_cp, v_dt, o.valor_previsto, 0, 0, 0, 0,
          'Em aberto', true, 'CP:'||gen_random_uuid()::text, o.placa, o.cooperativa, o.cooperativa_rateio, o.rateio, o.rateio_categorias, o.rateio_pendente, o.voluntario, o.associado, o.responsavel,
          'Pendente', o.observacao, case when o.etapa = 'Liberado p/ pagamento' then null else o.etapa end, o.banco, o.conta_bancaria_id,
          o.serie_id, v_antes+v_k+1, auth.uid(), auth.uid()) returning id into v_new;
      end if;
    end if;
    v_k := v_k + 1;
  end loop;
  if v_k = 0 then raise exception 'Nenhuma parcela cabe até a data final informada.'; end if;

  -- sobrando: cancela as excedentes
  for v_new in select unnest(v_tail[v_k+1:]) loop
    v_plano := v_plano || jsonb_build_object('acao','cancelar','id',v_new,'vencimento',(select vencimento from titulos_pagar where id=v_new));
    if not p_simular then
      perform pagar_cancelar(v_new, 'Repetição encurtada');
      perform set_config('nexa.interno','1',true);
    end if;
  end loop;

  if not p_simular then
    update pagar_series set periodicidade = p_periodicidade, intervalo_dias = case when p_periodicidade='personalizada' then p_intervalo end,
           data_fim = p_data_fim, quantidade = case when p_data_fim is null then v_antes + v_k end where id = o.serie_id;
    update titulos_pagar set parcela_total = v_antes + v_k where serie_id = o.serie_id and status <> 'Cancelado';
    insert into logs(empresa_id, usuario_id, acao, detalhe)
    values (o.empresa_id, auth.uid(), 'Contas a Pagar — repetição editada',
            o.fornecedor||' — a partir da parcela '||coalesce(o.parcela_num,0)||': '||p_periodicidade||', '||(v_antes+v_k)||' parcela(s)');
    perform set_config('nexa.interno','0',true);
  end if;
  return jsonb_build_object('ok', true, 'simulado', p_simular, 'antes', v_antes, 'total', v_antes + v_k, 'plano', v_plano);
end $function$;
grant execute on function public.pagar_serie_editar(uuid,text,int,date,int,date,boolean) to authenticated;
