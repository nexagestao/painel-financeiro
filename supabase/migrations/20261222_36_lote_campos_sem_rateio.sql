-- Edição em lote sem travar no rateio (pedido da Gabi, 22/12/2026, continuação da migração 35).
-- Fornecedor, departamento e observação não têm nada a ver com o rateio: no Contas a Pagar novo
-- passam a ser gravados direto no título, sem pagar_salvar (que revalida rateio por placa/cooperativa
-- e recusava despesas da Itraker com rateio antigo). Categoria, placa e cooperativa continuam pelo
-- pagar_salvar, porque mexem no rateio e nos campos obrigatórios.
create or replace function public.pagar_lote__um(p_tipo text, t titulos_pagar, p jsonb)
 returns numeric
 language plpgsql
 security definer
 set search_path to 'public'
as $function$
declare v_pago numeric; v_saldo numeric; q jsonb; c jsonb := coalesce(p->'campos','{}'); v_venc date;
  d jsonb := '{}'; v_forn uuid; v_forn_nome text;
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
    -- vencimento: à parte, sem revalidar rateio nem obrigatórios (migração 35)
    if c ? 'vencimento' then
      v_venc := (c->>'vencimento')::date;
      if t.status = 'Pago' then raise exception 'Despesa paga: o vencimento não muda (estorne o pagamento se precisar corrigir).'; end if;
      c := c - 'vencimento';
    end if;
    -- Contas a Pagar novo: fornecedor, departamento e observação vão direto (sem rateio)
    if t.controle_pagamentos then
      d := jsonb_strip_nulls(jsonb_build_object('fornecedor', c->'fornecedor', 'departamento_id', c->'departamento_id', 'observacao', c->'observacao'));
      if c ? 'departamento_id' and not (d ? 'departamento_id') then d := d || '{"departamento_id":""}'; end if;
      if c ? 'observacao' and not (d ? 'observacao') then d := d || '{"observacao":""}'; end if;
      c := c - 'fornecedor' - 'departamento_id' - 'observacao';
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
        if not (c ?| array['conta_codigo','placa','cooperativa']) then perform set_config('nexa.lote_sem_obrig','1',true); end if;
        perform pagar_salvar(q);
        perform set_config('nexa.lote_sem_obrig','',true);
      else
        perform pagar_editar_antigo(t.id, to_jsonb(t) || c);
      end if;
    end if;
    -- gravações diretas, por último (a edição acima parte dos valores antigos e não pode desfazê-las)
    if d ? 'fornecedor' then
      v_forn_nome := nullif(trim(d->>'fornecedor'),'');
      if v_forn_nome is null then raise exception 'Informe o fornecedor.'; end if;
      insert into fornecedores(empresa_id, nome) values (t.empresa_id, v_forn_nome)
        on conflict (empresa_id, nome_normalizado) do nothing;
      select id, nome into v_forn, v_forn_nome from fornecedores
       where empresa_id = t.empresa_id and nome_normalizado = upper(regexp_replace(trim(v_forn_nome), '\s+', ' ', 'g'));
      update titulos_pagar set fornecedor = v_forn_nome, fornecedor_id = v_forn where id = t.id;
    end if;
    if d ? 'departamento_id' then
      if nullif(d->>'departamento_id','') is not null and not exists (select 1 from departamentos where id = (d->>'departamento_id')::uuid and empresa_id = t.empresa_id) then
        raise exception 'Departamento inválido.'; end if;
      update titulos_pagar set departamento_id = nullif(d->>'departamento_id','')::uuid where id = t.id;
    end if;
    if d ? 'observacao' then
      update titulos_pagar set observacao = nullif(d->>'observacao','') where id = t.id;
    end if;
    if v_venc is not null and v_venc is distinct from t.vencimento then
      update titulos_pagar set vencimento = v_venc where id = t.id;
    end if;
    return t.valor_previsto;
  end if;
end $function$;
