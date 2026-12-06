-- ===== Contas a Pagar: conta de pagamento, boleto e dados do fornecedor =====
-- Conta bancária prevista para pagar a despesa (vira o padrão na baixa e alimenta
-- a conciliação) e linha digitável do boleto.
alter table public.titulos_pagar
  add column if not exists conta_bancaria_id uuid references public.contas_bancarias(id),
  add column if not exists linha_digitavel text;
comment on column public.titulos_pagar.conta_bancaria_id is 'Conta bancária prevista para o pagamento (padrão na baixa)';

-- Fornecedor: como recebe (PIX, transferência ou boleto) e se já está cadastrado
-- como favorecido na Hinova Pay (exigido para fazer PIX por lá).
alter table public.fornecedores
  add column if not exists recebe_por text check (recebe_por in ('PIX','Transferência','Boleto')),
  add column if not exists hinova_cadastrado boolean not null default false;

create or replace function public.pagar_salvar(p jsonb) returns jsonb
language plpgsql security definer set search_path to 'public' as $$
declare
  v_emp uuid := (p->>'empresa_id')::uuid;
  v_id uuid := nullif(p->>'id','')::uuid;
  v_forn_nome text := nullif(trim(p->>'fornecedor'),'');
  v_forn uuid; v_conta text := nullif(trim(p->>'conta_codigo'),'');
  v_venc date := (p->>'vencimento')::date;
  v_valor numeric := round((p->>'valor_previsto')::numeric, 2);
  v_comp date := nullif(p->>'competencia_data','')::date;
  v_old record; v_serie uuid; v_n int; v_i int; v_dt date; v_cp date;
  v_ids uuid[] := '{}'; v_new uuid; v_escopo text := coalesce(p->>'escopo','esta');
  v_delta int; v_dup jsonb;
  v_cb uuid := nullif(p->>'conta_bancaria_id','')::uuid;
  v_ld text := nullif(regexp_replace(coalesce(p->>'linha_digitavel',''),'\s+',' ','g'),'');
begin
  if not pagar_pode_operar(v_emp) then raise exception 'Sem permissão para operar o Contas a Pagar.'; end if;
  if v_forn_nome is null then raise exception 'Informe o fornecedor.'; end if;
  if v_venc is null then raise exception 'Informe o vencimento.'; end if;
  if v_valor is null or v_valor <= 0 then raise exception 'Informe um valor maior que zero.'; end if;
  if v_conta is null or not exists (select 1 from plano_contas where empresa_id = v_emp and codigo = v_conta and tipo = 'A' and ativa) then
    raise exception 'Categoria (conta do plano) inválida ou inativa: %', coalesce(v_conta,'(vazia)');
  end if;
  if nullif(p->>'departamento_id','') is not null and not exists (select 1 from departamentos where id = (p->>'departamento_id')::uuid and empresa_id = v_emp) then
    raise exception 'Departamento inválido.';
  end if;
  if v_cb is not null and not exists (select 1 from contas_bancarias where id = v_cb and empresa_id = v_emp) then
    raise exception 'Conta bancária de pagamento inválida.';
  end if;
  v_comp := coalesce(date_trunc('month', v_comp)::date, date_trunc('month', v_venc)::date);

  -- fornecedor: reaproveita o cadastro pelo nome normalizado
  insert into fornecedores(empresa_id, nome) values (v_emp, v_forn_nome)
  on conflict (empresa_id, nome_normalizado) do nothing;
  select id, nome into v_forn, v_forn_nome from fornecedores
   where empresa_id = v_emp and nome_normalizado = upper(regexp_replace(trim(v_forn_nome), '\s+', ' ', 'g'));

  perform set_config('nexa.interno','1',true);

  if v_id is null then
    -- aviso de duplicidade (mesmo fornecedor, vencimento e valor, não cancelado)
    if coalesce((p->>'confirmar_duplicidade')::boolean, false) = false then
      select jsonb_agg(jsonb_build_object('id',id,'descricao',descricao,'status',status)) into v_dup
        from titulos_pagar where empresa_id = v_emp and fornecedor_id = v_forn and vencimento = v_venc
         and valor_previsto = v_valor and status <> 'Cancelado';
      if v_dup is not null then
        perform set_config('nexa.interno','0',true);
        return jsonb_build_object('ok', false, 'aviso', 'duplicidade', 'existentes', v_dup);
      end if;
    end if;

    v_n := 1;
    if coalesce((p->>'repetir')::boolean,false) then
      if p->>'periodicidade' not in ('semanal','quinzenal','mensal','anual','personalizada') then
        raise exception 'Periodicidade inválida.'; end if;
      if p->>'periodicidade' = 'personalizada' and coalesce((p->>'intervalo_dias')::int,0) <= 0 then
        raise exception 'Informe o intervalo em dias.'; end if;
      if nullif(p->>'quantidade','') is null and nullif(p->>'data_fim','') is null then
        raise exception 'Informe a quantidade de ocorrências ou a data de encerramento.'; end if;
      insert into pagar_series(empresa_id, periodicidade, intervalo_dias, data_inicio, data_fim, quantidade)
      values (v_emp, p->>'periodicidade', nullif(p->>'intervalo_dias','')::int, v_venc,
              nullif(p->>'data_fim','')::date, nullif(p->>'quantidade','')::int)
      returning id into v_serie;
      v_n := least(coalesce(nullif(p->>'quantidade','')::int, 120), 120);
    end if;

    for v_i in 0..v_n-1 loop
      v_dt := case p->>'periodicidade'
                when 'semanal' then v_venc + 7*v_i
                when 'quinzenal' then v_venc + 15*v_i
                when 'anual' then (v_venc + make_interval(years => v_i))::date
                when 'personalizada' then v_venc + (p->>'intervalo_dias')::int * v_i
                else (v_venc + make_interval(months => v_i))::date end;
      exit when v_serie is not null and nullif(p->>'data_fim','') is not null and v_dt > (p->>'data_fim')::date;
      v_cp := case when v_serie is null then v_comp
                   when p->>'periodicidade' = 'mensal' then (v_comp + make_interval(months => v_i))::date
                   when p->>'periodicidade' = 'anual' then (v_comp + make_interval(years => v_i))::date
                   else date_trunc('month', v_comp + (v_dt - v_venc))::date end;
      insert into titulos_pagar(empresa_id, controle_pagamentos, origem, fornecedor, fornecedor_id, descricao,
        conta_codigo, departamento_id, competencia, competencia_data, emissao, vencimento, valor_previsto,
        valor_pago, juros, multa, desconto, status, recorrente, documento, nota_fiscal, placa, cooperativa,
        responsavel, doc_situacao, anexo_url, observacao, etapa, banco, serie_id, parcela_num, parcela_total, created_by, updated_by,
        conta_bancaria_id, linha_digitavel)
      values (v_emp, true, coalesce(p->>'origem','manual'), v_forn_nome, v_forn, nullif(p->>'descricao',''),
        v_conta, nullif(p->>'departamento_id','')::uuid, to_char(v_cp,'MM/YYYY'), v_cp,
        nullif(p->>'emissao','')::date, v_dt, v_valor, 0, 0, 0, 0, 'Em aberto', v_serie is not null,
        'CP:'||gen_random_uuid()::text, nullif(p->>'nota_fiscal',''), nullif(upper(trim(p->>'placa')),''),
        nullif(p->>'cooperativa',''), nullif(p->>'responsavel',''), coalesce(nullif(p->>'doc_situacao',''),'Pendente'),
        nullif(p->>'anexo_url',''), nullif(p->>'observacao',''), nullif(p->>'etapa',''), nullif(p->>'forma_pagamento',''),
        v_serie, case when v_serie is null then nullif(p->>'parcela_num','')::int else v_i+1 end,
        case when v_serie is null then nullif(p->>'parcela_total','')::int else null end, auth.uid(), auth.uid(),
        v_cb, case when v_i = 0 then v_ld else null end)
      returning id into v_new;
      v_ids := v_ids || v_new;
    end loop;
    if v_serie is not null then
      update titulos_pagar set parcela_total = array_length(v_ids,1) where serie_id = v_serie;
    end if;
  else
    select * into v_old from titulos_pagar where id = v_id and empresa_id = v_emp for update;
    if not found or not v_old.controle_pagamentos then raise exception 'Título não encontrado no Contas a Pagar.'; end if;
    if v_old.status = 'Cancelado' then raise exception 'Título cancelado não pode ser editado.'; end if;
    if v_valor < coalesce((select sum(valor_principal) from pagar_pagamentos where titulo_id = v_id and not estornado),0) - 0.005 then
      raise exception 'O valor da despesa não pode ficar abaixo do que já foi pago.';
    end if;
    v_delta := v_venc - v_old.vencimento;
    -- escopo: 'esta' = só este título; 'seguintes' = este e os próximos da série ainda sem pagamento
    for v_new in
      select t.id from titulos_pagar t
       where t.id = v_id
          or (v_escopo = 'seguintes' and v_old.serie_id is not null and t.serie_id = v_old.serie_id
              and t.parcela_num > v_old.parcela_num and t.status = 'Em aberto'
              and not exists (select 1 from pagar_pagamentos x where x.titulo_id = t.id and not x.estornado))
    loop
      update titulos_pagar t set fornecedor = v_forn_nome, fornecedor_id = v_forn, descricao = nullif(p->>'descricao',''),
        conta_codigo = v_conta, departamento_id = nullif(p->>'departamento_id','')::uuid,
        competencia_data = case when t.id = v_id then v_comp else date_trunc('month', coalesce(t.competencia_data, v_comp) + (v_comp - coalesce(v_old.competencia_data, v_comp)))::date end,
        emissao = case when t.id = v_id then nullif(p->>'emissao','')::date else t.emissao end,
        vencimento = case when t.id = v_id then v_venc else t.vencimento + v_delta end,
        valor_previsto = v_valor, nota_fiscal = case when t.id = v_id then nullif(p->>'nota_fiscal','') else t.nota_fiscal end,
        placa = nullif(upper(trim(p->>'placa')),''), cooperativa = nullif(p->>'cooperativa',''),
        responsavel = nullif(p->>'responsavel',''),
        doc_situacao = case when t.id = v_id then coalesce(nullif(p->>'doc_situacao',''),'Pendente') else t.doc_situacao end,
        anexo_url = case when t.id = v_id then nullif(p->>'anexo_url','') else t.anexo_url end,
        observacao = nullif(p->>'observacao',''), etapa = nullif(p->>'etapa',''),
        banco = nullif(p->>'forma_pagamento',''), updated_by = auth.uid(),
        conta_bancaria_id = v_cb, linha_digitavel = case when t.id = v_id then v_ld else t.linha_digitavel end
      where t.id = v_new;
      update titulos_pagar t set competencia = to_char(t.competencia_data,'MM/YYYY') where t.id = v_new;
      perform pagar_recalcular(v_new);
      perform set_config('nexa.interno','1',true);
      v_ids := v_ids || v_new;
    end loop;
  end if;
  perform set_config('nexa.interno','0',true);
  return jsonb_build_object('ok', true, 'ids', to_jsonb(v_ids), 'serie_id', v_serie);
end $$;
