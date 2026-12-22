-- Edição em lote: troca de VENCIMENTO (pedido da Gabi, 22/12/2026).
-- Antes o lote recusava datas ("datas e valores nunca mudam em lote") e qualquer edição passava por
-- pagar_salvar, que revalida o rateio por placa/cooperativa: despesas da HUB com rateio antigo eram
-- recusadas mesmo quando a mudança não tinha nada a ver com o rateio.
-- Agora:
--  - 'vencimento' é campo permitido no lote;
--  - a data é gravada direto no título (sem pagar_salvar), então o rateio NÃO é revalidado por isso;
--  - despesa paga ou cancelada é recusada (o gatilho titulo_pagar_trava_pago também protege);
--  - valores continuam sem mudar em lote; a auditoria (gatilho auditar) registra a troca.
create or replace function public.pagar_lote__um(p_tipo text, t titulos_pagar, p jsonb)
 returns numeric
 language plpgsql
 security definer
 set search_path to 'public'
as $function$
declare v_pago numeric; v_saldo numeric; q jsonb; c jsonb := coalesce(p->'campos','{}'); v_venc date;
begin
  if t.status = 'Cancelado' then raise exception 'Despesa cancelada.'; end if;
  if p_tipo = 'baixar' then
    if not t.controle_pagamentos then raise exception 'Lançamento antigo (MGF/planilha): a baixa vem do relatório, não do lote.'; end if;
    select coalesce(sum(valor_principal),0) into v_pago from pagar_pagamentos where titulo_id = t.id and not estornado;
    if v_pago > 0.005 and t.valor_previsto - v_pago > 0.005 then raise exception 'Pagamento parcial em andamento: dê a baixa pelo título.'; end if;
    v_saldo := round(t.valor_previsto - v_pago, 2);
    if v_saldo <= 0.005 then raise exception 'Já está pago.'; end if;
    perform pagar_registrar_pagamento(jsonb_build_object('titulo_id', t.id, 'data_pagamento', p->>'data',
      'valor_principal', v_saldo, 'conta_bancaria_id', p->>'conta', 'forma_pagamento', nullif(p->>'forma',''),
      'origem', 'lote', 'observacao', 'Baixa em lote'));
    return v_saldo;
  elsif p_tipo = 'cancelar' then
    if not t.controle_pagamentos then raise exception 'Lançamento antigo (MGF/planilha): não se cancela em lote.'; end if;
    perform pagar_cancelar(t.id, p->>'motivo');
    return t.valor_previsto;
  else
    -- vencimento: tratado à parte, sem revalidar rateio nem obrigatórios
    if c ? 'vencimento' then
      v_venc := (c->>'vencimento')::date;
      if t.status = 'Pago' then raise exception 'Despesa paga: o vencimento não muda (estorne o pagamento se precisar corrigir).'; end if;
      c := c - 'vencimento';
    end if;
    if c <> '{}' then
      if t.controle_pagamentos then
        q := jsonb_build_object('empresa_id', t.empresa_id, 'id', t.id, 'escopo', 'esta',
          'fornecedor', t.fornecedor, 'conta_codigo', t.conta_codigo, 'vencimento', t.vencimento,
          'valor_previsto', t.valor_previsto, 'competencia_data', t.competencia_data, 'emissao', t.emissao,
          'departamento_id', t.departamento_id, 'conta_bancaria_id', t.conta_bancaria_id,
          'linha_digitavel', t.linha_digitavel, 'placa', t.placa, 'cooperativa', t.cooperativa,
          'voluntario', t.voluntario, 'associado', t.associado, 'rateio', t.rateio,
          'descricao', t.descricao, 'nota_fiscal', t.nota_fiscal, 'responsavel', t.responsavel,
          'doc_situacao', t.doc_situacao, 'anexo_url', t.anexo_url, 'observacao', t.observacao,
          'etapa', t.etapa, 'forma_pagamento', t.banco,
          'rateio_categorias', case when c ? 'conta_codigo' then null else t.rateio_categorias end) || c;
        if c ? 'cooperativa' then q := q || '{"rateio":null}'; end if;
        -- campos obrigatórios da categoria só são cobrados se o lote mexe em categoria, placa ou cooperativa
        if not (c ?| array['conta_codigo','placa','cooperativa']) then perform set_config('nexa.lote_sem_obrig','1',true); end if;
        perform pagar_salvar(q);
        perform set_config('nexa.lote_sem_obrig','',true);
      else
        perform pagar_editar_antigo(t.id, to_jsonb(t) || c);
      end if;
    end if;
    -- por último, para a edição acima (que parte do vencimento antigo) não desfazer a troca
    if v_venc is not null and v_venc is distinct from t.vencimento then
      update titulos_pagar set vencimento = v_venc where id = t.id;
    end if;
    return t.valor_previsto;
  end if;
end $function$;

create or replace function public.pagar_lote(p_empresa uuid, p_tipo text, p_ids uuid[], p jsonb, p_simular boolean default true, p_chave uuid default null::uuid)
 returns jsonb
 language plpgsql
 security definer
 set search_path to 'public'
as $function$
declare
  t titulos_pagar; v numeric; v_lote uuid; v_ok jsonb := '[]'; v_rec jsonb := '[]'; v_tot numeric := 0;
  c jsonb := coalesce(p->'campos','{}'); k text; v_ids uuid[];
  permitidos text[] := array['conta_codigo','departamento_id','cooperativa','fornecedor','placa','observacao','vencimento'];
begin
  if not pagar_pode_operar(p_empresa) then raise exception 'Sem permissão para operar o Contas a Pagar.'; end if;
  if p_tipo not in ('baixar','editar','cancelar') then raise exception 'Ação de lote inválida.'; end if;
  select array_agg(distinct x) into v_ids from unnest(p_ids) x where x is not null;
  if v_ids is null then raise exception 'Selecione pelo menos uma despesa.'; end if;
  if array_length(v_ids,1) > 300 then raise exception 'Até 300 despesas por lote (selecionadas: %).', array_length(v_ids,1); end if;

  if not p_simular and p_chave is not null then
    select id into v_lote from pagar_lotes where chave_idempotencia = p_chave;
    if found then return jsonb_build_object('ok', true, 'repetido', true, 'lote_id', v_lote); end if;
  end if;

  if p_tipo = 'baixar' then
    if nullif(p->>'data','') is null then raise exception 'Informe a data do pagamento.'; end if;
    if (p->>'data')::date > current_date then raise exception 'A data do pagamento não pode ser futura.'; end if;
    if nullif(p->>'conta','') is null or not exists (select 1 from contas_bancarias where id = (p->>'conta')::uuid and empresa_id = p_empresa) then
      raise exception 'Escolha a conta bancária do pagamento.'; end if;
  elsif p_tipo = 'cancelar' then
    if coalesce(trim(p->>'motivo'),'') = '' then raise exception 'Informe o motivo do cancelamento.'; end if;
  else
    if jsonb_typeof(c) <> 'object' or c = '{}' then raise exception 'Escolha pelo menos um campo para alterar.'; end if;
    for k in select jsonb_object_keys(c) loop
      if not k = any(permitidos) then raise exception 'Campo % não pode ser alterado em lote (valores nunca mudam em lote).', k; end if;
    end loop;
    if c ? 'fornecedor' and coalesce(trim(c->>'fornecedor'),'') = '' then raise exception 'Informe o fornecedor.'; end if;
    if c ? 'conta_codigo' and not exists (select 1 from plano_contas where empresa_id = p_empresa and codigo = c->>'conta_codigo' and tipo = 'A' and ativa) then
      raise exception 'Categoria inválida ou inativa.'; end if;
    if c ? 'vencimento' then
      if coalesce(c->>'vencimento','') !~ '^\d{4}-\d{2}-\d{2}$' then raise exception 'Informe a nova data de vencimento.'; end if;
      perform (c->>'vencimento')::date;
    end if;
  end if;

  if not p_simular then
    insert into pagar_lotes(empresa_id, tipo, parametros, titulos, qtd, chave_idempotencia)
    values (p_empresa, p_tipo, coalesce(p,'{}'), v_ids, array_length(v_ids,1), p_chave) returning id into v_lote;
    perform set_config('nexa.lote', v_lote::text, true);
  end if;

  for t in select * from titulos_pagar where id = any(v_ids) and empresa_id = p_empresa order by vencimento, fornecedor loop
    if p_simular then
      begin
        v := pagar_lote__um(p_tipo, t, p);
        raise exception using errcode = 'NXSIM', message = 'simulado';
      exception when others then
        if sqlstate = 'NXSIM' then
          v_ok := v_ok || jsonb_build_object('id', t.id, 'fornecedor', t.fornecedor, 'vencimento', t.vencimento, 'valor', v);
          v_tot := v_tot + v;
        else
          v_rec := v_rec || jsonb_build_object('id', t.id, 'fornecedor', t.fornecedor, 'vencimento', t.vencimento, 'valor', t.valor_previsto, 'motivo', sqlerrm);
        end if;
      end;
    else
      begin
        v := pagar_lote__um(p_tipo, t, p);
      exception when others then
        raise exception 'Nada foi gravado. Falhou: % (venc. %, R$ %): %', t.fornecedor, to_char(t.vencimento,'DD/MM/YYYY'),
          to_char(t.valor_previsto,'FM999G999G990D00'), sqlerrm;
      end;
      v_ok := v_ok || jsonb_build_object('id', t.id, 'fornecedor', t.fornecedor, 'vencimento', t.vencimento, 'valor', v);
      v_tot := v_tot + v;
    end if;
  end loop;

  select v_rec || coalesce(jsonb_agg(jsonb_build_object('id', x, 'fornecedor', '—', 'motivo', 'Despesa não encontrada.')),'[]')
    into v_rec from unnest(v_ids) x where not exists (select 1 from titulos_pagar where id = x and empresa_id = p_empresa);
  if not p_simular and jsonb_array_length(v_rec) > 0 then raise exception 'Nada foi gravado: há despesa não encontrada no lote.'; end if;

  if not p_simular then
    update pagar_lotes set valor = round(v_tot,2) where id = v_lote;
    perform set_config('nexa.lote', '', true);
    insert into logs(empresa_id, usuario_id, acao, detalhe)
    values (p_empresa, auth.uid(), 'Contas a Pagar — lote ('||p_tipo||')',
            jsonb_array_length(v_ok)||' despesa(s) — R$ '||to_char(v_tot,'FM999G999G990D00')
            ||case when c ? 'vencimento' then ' — novo vencimento '||to_char((c->>'vencimento')::date,'DD/MM/YYYY') else '' end);
  end if;
  return jsonb_build_object('ok', true, 'simulado', p_simular, 'lote_id', v_lote, 'tipo', p_tipo,
    'aceitos', v_ok, 'recusados', v_rec, 'qtd', jsonb_array_length(v_ok), 'valor', round(v_tot,2));
end $function$;
