-- ===== Contas a Pagar: cooperativas, voluntários, associado, campos obrigatórios e rateio =====
-- Cadastros de apoio (por empresa). O texto da cooperativa continua em
-- titulos_pagar.cooperativa (é o que o "Resultado por Cooperativa" lê).
create table if not exists public.cooperativas (
  id uuid primary key default gen_random_uuid(),
  empresa_id uuid not null references public.empresas(id),
  nome text not null,
  nome_normalizado text generated always as (upper(regexp_replace(trim(nome),'\s+',' ','g'))) stored,
  regional text,
  ativa boolean not null default true,
  created_at timestamptz not null default now(),
  unique (empresa_id, nome_normalizado)
);
create table if not exists public.voluntarios (
  id uuid primary key default gen_random_uuid(),
  empresa_id uuid not null references public.empresas(id),
  nome text not null,
  nome_normalizado text generated always as (upper(regexp_replace(trim(nome),'\s+',' ','g'))) stored,
  cooperativa_id uuid references public.cooperativas(id),
  ativo boolean not null default true,
  created_at timestamptz not null default now(),
  unique (empresa_id, nome_normalizado)
);
alter table public.cooperativas enable row level security;
alter table public.voluntarios enable row level security;
drop policy if exists cooperativas_select on public.cooperativas;
drop policy if exists cooperativas_admin on public.cooperativas;
drop policy if exists voluntarios_select on public.voluntarios;
drop policy if exists voluntarios_admin on public.voluntarios;
create policy cooperativas_select on public.cooperativas for select using (empresa_id in (select empresas_do_usuario()));
create policy cooperativas_admin on public.cooperativas for all using (is_admin() and empresa_id in (select empresas_do_usuario())) with check (is_admin() and empresa_id in (select empresas_do_usuario()));
create policy voluntarios_select on public.voluntarios for select using (empresa_id in (select empresas_do_usuario()));
create policy voluntarios_admin on public.voluntarios for all using (is_admin() and empresa_id in (select empresas_do_usuario())) with check (is_admin() and empresa_id in (select empresas_do_usuario()));
drop trigger if exists aud_cooperativas on public.cooperativas;
create trigger aud_cooperativas after insert or update or delete on public.cooperativas for each row execute function auditar();
drop trigger if exists aud_voluntarios on public.voluntarios;
create trigger aud_voluntarios after insert or update or delete on public.voluntarios for each row execute function auditar();

-- Título: voluntário, associado e rateio [{cooperativa, pct}] (soma 100).
-- cooperativa_rateio (já existente) recebe os nomes, para compatibilidade.
alter table public.titulos_pagar
  add column if not exists voluntario text,
  add column if not exists associado text,
  add column if not exists rateio jsonb;

-- Regra dos campos obrigatórios por categoria. Devolve o que falta (vazio = ok).
--  2.1 Sinistro, 2.2 Assistência, 2.3 Rastreador: placa, cooperativa, voluntário e associado.
--     Se a despesa for rateada (conta coletiva, ex. mensalidade da central), basta o rateio.
--  3.3.6 Viagens e Deslocamentos: cooperativa (ou rateio).
create or replace function public.pagar_campos_faltando(p_conta text, p_placa text, p_coop text, p_vol text, p_assoc text, p_rateio jsonb)
returns text[] language sql immutable set search_path to 'public' as $$
  select case
    when p_conta ~ '^2\.(1|2|3)(\.|$)' then
      case when p_rateio is not null and jsonb_array_length(p_rateio) > 1 then '{}'::text[]
      else array_remove(array[
        case when nullif(trim(p_placa),'') is null then 'placa' end,
        case when nullif(trim(p_coop),'') is null then 'cooperativa' end,
        case when nullif(trim(p_vol),'') is null then 'voluntário' end,
        case when nullif(trim(p_assoc),'') is null then 'associado' end], null) end
    when p_conta ~ '^3\.3\.6(\.|$)' then
      case when nullif(trim(p_coop),'') is null and not (p_rateio is not null and jsonb_array_length(p_rateio) > 1)
           then array['cooperativa'] else '{}'::text[] end
    else '{}'::text[] end
$$;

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
  v_delta int; v_dup jsonb; v_valor_rat numeric;
  v_cb uuid := nullif(p->>'conta_bancaria_id','')::uuid;
  v_ld text := nullif(regexp_replace(coalesce(p->>'linha_digitavel',''),'\s+',' ','g'),'');
  v_placa text := nullif(upper(regexp_replace(coalesce(p->>'placa',''),'[^A-Za-z0-9]','','g')),'');
  v_coop text := nullif(regexp_replace(trim(coalesce(p->>'cooperativa','')),'\s+',' ','g'),'');
  v_vol text := nullif(regexp_replace(trim(coalesce(p->>'voluntario','')),'\s+',' ','g'),'');
  v_assoc text := nullif(regexp_replace(trim(coalesce(p->>'associado','')),'\s+',' ','g'),'');
  v_rat jsonb := case when jsonb_typeof(p->'rateio')='array' and jsonb_array_length(p->'rateio')>0 then p->'rateio' end;
  v_rat_nomes text[]; v_falta text[];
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
  -- rateio entre cooperativas: [{cooperativa, pct}], soma 100%
  if v_rat is not null then
    select array_agg(nome order by ord), round(sum(pct),2) into v_rat_nomes, v_valor_rat
      from (select regexp_replace(trim(e->>'cooperativa'),'\s+',' ','g') nome, (e->>'pct')::numeric pct, o ord
              from jsonb_array_elements(v_rat) with ordinality x(e,o)) r;
    if array_length(v_rat_nomes,1) < 2 then raise exception 'O rateio precisa de pelo menos duas cooperativas.'; end if;
    if exists (select 1 from unnest(v_rat_nomes) n where n is null or n = '') then raise exception 'Rateio: escolha a cooperativa de cada linha.'; end if;
    if (select count(distinct upper(n)) from unnest(v_rat_nomes) n) <> array_length(v_rat_nomes,1) then raise exception 'Rateio: cooperativa repetida.'; end if;
    if exists (select 1 from jsonb_array_elements(v_rat) e where coalesce((e->>'pct')::numeric,0) <= 0) then raise exception 'Rateio: todo percentual precisa ser maior que zero.'; end if;
    if abs(v_valor_rat - 100) > 0.05 then raise exception 'Rateio: os percentuais somam % %% (precisa fechar 100 %%).', v_valor_rat; end if;
    v_rat := (select jsonb_agg(jsonb_build_object('cooperativa', regexp_replace(trim(e->>'cooperativa'),'\s+',' ','g'), 'pct', round((e->>'pct')::numeric,4)) order by o)
                from jsonb_array_elements(v_rat) with ordinality x(e,o));
    v_coop := null;
  end if;
  -- cooperativas precisam estar no cadastro (quando ele existe)
  if exists (select 1 from cooperativas where empresa_id = v_emp) then
    if exists (select 1 from unnest(coalesce(v_rat_nomes,'{}') || coalesce(array[v_coop],'{}')) n
                where n is not null and not exists (select 1 from cooperativas c where c.empresa_id = v_emp and c.nome_normalizado = upper(n))) then
      raise exception 'Cooperativa fora do cadastro. Cadastre-a em "Cooperativas e voluntários".';
    end if;
  end if;
  -- campos obrigatórios por categoria (assistência, sinistro, rastreador, viagem)
  v_falta := pagar_campos_faltando(v_conta, v_placa, v_coop, v_vol, v_assoc, v_rat);
  -- (só cobra de quem já envia os campos novos: a versão anterior da tela não tem voluntário/associado)
  if p ? 'voluntario' and array_length(v_falta,1) > 0 then
    raise exception 'Para esta categoria, preencha: %.', array_to_string(v_falta, ', ');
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
        conta_bancaria_id, linha_digitavel, voluntario, associado, rateio, cooperativa_rateio)
      values (v_emp, true, coalesce(p->>'origem','manual'), v_forn_nome, v_forn, nullif(p->>'descricao',''),
        v_conta, nullif(p->>'departamento_id','')::uuid, to_char(v_cp,'MM/YYYY'), v_cp,
        nullif(p->>'emissao','')::date, v_dt, v_valor, 0, 0, 0, 0, 'Em aberto', v_serie is not null,
        'CP:'||gen_random_uuid()::text, nullif(p->>'nota_fiscal',''), v_placa,
        v_coop, nullif(p->>'responsavel',''), coalesce(nullif(p->>'doc_situacao',''),'Pendente'),
        nullif(p->>'anexo_url',''), nullif(p->>'observacao',''), nullif(p->>'etapa',''), nullif(p->>'forma_pagamento',''),
        v_serie, case when v_serie is null then nullif(p->>'parcela_num','')::int else v_i+1 end,
        case when v_serie is null then nullif(p->>'parcela_total','')::int else null end, auth.uid(), auth.uid(),
        v_cb, case when v_i = 0 then v_ld else null end, v_vol, v_assoc, v_rat, v_rat_nomes)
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
        placa = v_placa, cooperativa = v_coop, voluntario = v_vol, associado = v_assoc,
        rateio = v_rat, cooperativa_rateio = v_rat_nomes,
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
