-- ===== Contas a Pagar — Etapa 1: regras de integridade e funções de operação =====
-- Títulos do novo módulo (controle_pagamentos = true):
--  * status, valor_pago, pagamento, juros, multa e desconto são DERIVADOS dos pagamentos;
--  * não podem ser excluídos (usa-se cancelamento com motivo);
--  * só o administrador opera (decisão de 06/12/2026: "adm, gabi").

-- 1) Permissão de escrita em titulos_pagar: somente administrador
drop policy if exists titulos_pagar_insert on public.titulos_pagar;
drop policy if exists titulos_pagar_update on public.titulos_pagar;
create policy titulos_pagar_insert on public.titulos_pagar for insert to authenticated
  with check (is_admin() and empresa_id in (select empresas_do_usuario()));
create policy titulos_pagar_update on public.titulos_pagar for update to authenticated
  using (is_admin() and empresa_id in (select empresas_do_usuario()))
  with check (is_admin() and empresa_id in (select empresas_do_usuario()));

-- 2) Proteção dos campos derivados
create or replace function public.titulo_pagar_protege() returns trigger
language plpgsql security definer set search_path to 'public' as $$
begin
  if tg_op = 'DELETE' then
    if old.controle_pagamentos then
      raise exception 'Título do Contas a Pagar não pode ser excluído: use Cancelar (com motivo).';
    end if;
    if exists (select 1 from pagar_pagamentos p where p.titulo_id = old.id) then
      raise exception 'Título com pagamentos registrados não pode ser excluído.';
    end if;
    return old;
  end if;

  if not old.controle_pagamentos then
    if new.controle_pagamentos and coalesce(current_setting('nexa.interno', true),'') <> '1' then
      raise exception 'Ativação do controle de pagamentos só pelas funções do sistema.';
    end if;
    return new;
  end if;

  if coalesce(current_setting('nexa.interno', true),'') = '1' then
    return new;  -- alteração feita pelas funções pagar_*
  end if;

  -- edição direta: campos derivados e de controle voltam ao valor anterior
  new.controle_pagamentos := true;
  new.empresa_id := old.empresa_id;
  new.status := old.status; new.valor_pago := old.valor_pago; new.pagamento := old.pagamento;
  new.juros := old.juros; new.multa := old.multa; new.desconto := old.desconto;
  new.cancelado_em := old.cancelado_em; new.cancelado_por := old.cancelado_por;
  new.cancelamento_motivo := old.cancelamento_motivo;
  new.origem := old.origem; new.created_by := old.created_by;
  if new.valor_previsto is distinct from old.valor_previsto
     and new.valor_previsto < coalesce((select sum(valor_principal) from pagar_pagamentos
                                         where titulo_id = old.id and not estornado),0) - 0.005 then
    raise exception 'O valor da despesa não pode ficar abaixo do que já foi pago.';
  end if;
  new.updated_by := auth.uid();
  return new;
end $$;
revoke execute on function public.titulo_pagar_protege() from public, anon, authenticated;
create trigger titulos_pagar_protege before update or delete on public.titulos_pagar
  for each row execute function titulo_pagar_protege();

-- 3) Recalcula a situação a partir dos pagamentos
create or replace function public.pagar_recalcular(p_titulo uuid) returns void
language plpgsql security definer set search_path to 'public' as $$
declare t record; s record; st text;
begin
  select * into t from titulos_pagar where id = p_titulo;
  select coalesce(sum(valor_principal),0) principal, coalesce(sum(juros),0) juros,
         coalesce(sum(multa),0) multa, coalesce(sum(desconto),0) desconto,
         coalesce(sum(valor_total),0) total, max(data_pagamento) ultima, count(*) n
    into s from pagar_pagamentos where titulo_id = p_titulo and not estornado;
  st := case when t.cancelado_em is not null then 'Cancelado'
             when s.n > 0 and s.principal >= t.valor_previsto - 0.005 then 'Pago'
             when s.n > 0 then 'Parcialmente pago'
             else 'Em aberto' end;
  perform set_config('nexa.interno','1',true);
  update titulos_pagar set status = st, valor_pago = s.total, pagamento = s.ultima,
         juros = s.juros, multa = s.multa, desconto = s.desconto,
         updated_by = auth.uid()
   where id = p_titulo;
  perform set_config('nexa.interno','0',true);
end $$;
revoke execute on function public.pagar_recalcular(uuid) from public, anon, authenticated;

-- helper de autorização
create or replace function public.pagar_pode_operar(p_empresa uuid) returns boolean
language sql stable security definer set search_path to 'public' as $$
  select is_admin() and p_empresa in (select empresas_do_usuario());
$$;
revoke execute on function public.pagar_pode_operar(uuid) from public, anon;
grant execute on function public.pagar_pode_operar(uuid) to authenticated;

-- 4) Salvar despesa (novo ou edição; recorrência)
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
        responsavel, doc_situacao, anexo_url, observacao, etapa, banco, serie_id, parcela_num, parcela_total, created_by, updated_by)
      values (v_emp, true, coalesce(p->>'origem','manual'), v_forn_nome, v_forn, nullif(p->>'descricao',''),
        v_conta, nullif(p->>'departamento_id','')::uuid, to_char(v_cp,'MM/YYYY'), v_cp,
        nullif(p->>'emissao','')::date, v_dt, v_valor, 0, 0, 0, 0, 'Em aberto', v_serie is not null,
        'CP:'||gen_random_uuid()::text, nullif(p->>'nota_fiscal',''), nullif(upper(trim(p->>'placa')),''),
        nullif(p->>'cooperativa',''), nullif(p->>'responsavel',''), coalesce(nullif(p->>'doc_situacao',''),'Pendente'),
        nullif(p->>'anexo_url',''), nullif(p->>'observacao',''), nullif(p->>'etapa',''), nullif(p->>'forma_pagamento',''),
        v_serie, case when v_serie is null then nullif(p->>'parcela_num','')::int else v_i+1 end,
        case when v_serie is null then nullif(p->>'parcela_total','')::int else null end, auth.uid(), auth.uid())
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
        banco = nullif(p->>'forma_pagamento',''), updated_by = auth.uid()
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
revoke execute on function public.pagar_salvar(jsonb) from public, anon;
grant execute on function public.pagar_salvar(jsonb) to authenticated;

-- 5) Registrar pagamento (integral ou parcial)
--    valor_principal = parte da despesa quitada (inclui o desconto obtido);
--    valor_total (saída de caixa) = principal + juros + multa - desconto.
create or replace function public.pagar_registrar_pagamento(p jsonb) returns jsonb
language plpgsql security definer set search_path to 'public' as $$
declare
  v_tit uuid := (p->>'titulo_id')::uuid; t record; v_pago numeric; v_saldo numeric; v_id uuid;
  v_princ numeric := round(coalesce((p->>'valor_principal')::numeric,0),2);
  v_jur numeric := round(coalesce(nullif(p->>'juros','')::numeric,0),2);
  v_mul numeric := round(coalesce(nullif(p->>'multa','')::numeric,0),2);
  v_des numeric := round(coalesce(nullif(p->>'desconto','')::numeric,0),2);
  v_data date := (p->>'data_pagamento')::date;
  v_chave uuid := nullif(p->>'chave_idempotencia','')::uuid;
  v_conta uuid := nullif(p->>'conta_bancaria_id','')::uuid;
begin
  if v_chave is not null then
    select id into v_id from pagar_pagamentos where chave_idempotencia = v_chave;
    if found then return jsonb_build_object('ok', true, 'pagamento_id', v_id, 'repetido', true); end if;
  end if;
  select * into t from titulos_pagar where id = v_tit for update;
  if not found or not t.controle_pagamentos then raise exception 'Título não encontrado no Contas a Pagar.'; end if;
  if not pagar_pode_operar(t.empresa_id) then raise exception 'Sem permissão para registrar pagamentos.'; end if;
  if t.status = 'Cancelado' then raise exception 'Título cancelado.'; end if;
  if v_data is null then raise exception 'Informe a data do pagamento.'; end if;
  if v_data > current_date then raise exception 'A data do pagamento não pode ser futura.'; end if;
  if v_princ <= 0 then raise exception 'Informe o valor quitado da despesa.'; end if;
  if v_des > v_princ then raise exception 'O desconto não pode ser maior que o valor quitado.'; end if;
  if v_conta is not null and not exists (select 1 from contas_bancarias where id = v_conta and empresa_id = t.empresa_id) then
    raise exception 'Conta bancária inválida.'; end if;
  select coalesce(sum(valor_principal),0) into v_pago from pagar_pagamentos where titulo_id = v_tit and not estornado;
  v_saldo := t.valor_previsto - v_pago;
  if v_saldo <= 0.005 then raise exception 'Título já está quitado — nada a pagar.'; end if;
  if v_princ > v_saldo + 0.005 then
    raise exception 'Valor quitado excede o saldo em aberto de R$ %.', to_char(v_saldo,'FM999G999G990D00');
  end if;
  insert into pagar_pagamentos(empresa_id, titulo_id, data_pagamento, valor_principal, juros, multa, desconto,
     conta_bancaria_id, forma_pagamento, comprovante_url, observacao, bordero_item_id, origem, chave_idempotencia)
  values (t.empresa_id, v_tit, v_data, v_princ, v_jur, v_mul, v_des, v_conta, nullif(p->>'forma_pagamento',''),
     nullif(p->>'comprovante_url',''), nullif(p->>'observacao',''), nullif(p->>'bordero_item_id','')::uuid,
     coalesce(nullif(p->>'origem',''),'manual'), v_chave)
  returning id into v_id;
  perform pagar_recalcular(v_tit);
  insert into logs(empresa_id, usuario_id, acao, detalhe)
  values (t.empresa_id, auth.uid(), 'Contas a Pagar — pagamento',
          t.fornecedor||' — R$ '||to_char(v_princ+v_jur+v_mul-v_des,'FM999G999G990D00')||' em '||to_char(v_data,'DD/MM/YYYY'));
  return jsonb_build_object('ok', true, 'pagamento_id', v_id,
     'status', (select status from titulos_pagar where id = v_tit));
end $$;
revoke execute on function public.pagar_registrar_pagamento(jsonb) from public, anon;
grant execute on function public.pagar_registrar_pagamento(jsonb) to authenticated;

-- 6) Estornar pagamento (nada é apagado)
create or replace function public.pagar_estornar_pagamento(p_pagamento uuid, p_motivo text) returns jsonb
language plpgsql security definer set search_path to 'public' as $$
declare g record;
begin
  select * into g from pagar_pagamentos where id = p_pagamento for update;
  if not found then raise exception 'Pagamento não encontrado.'; end if;
  if not pagar_pode_operar(g.empresa_id) then raise exception 'Sem permissão para estornar.'; end if;
  if g.estornado then raise exception 'Pagamento já estornado.'; end if;
  if coalesce(trim(p_motivo),'') = '' then raise exception 'Informe o motivo do estorno.'; end if;
  perform 1 from titulos_pagar where id = g.titulo_id for update;
  update pagar_pagamentos set estornado = true, estornado_em = now(), estornado_por = auth.uid(), estorno_motivo = trim(p_motivo)
   where id = p_pagamento;
  perform pagar_recalcular(g.titulo_id);
  insert into logs(empresa_id, usuario_id, acao, detalhe)
  values (g.empresa_id, auth.uid(), 'Contas a Pagar — estorno', p_pagamento::text||' — '||trim(p_motivo));
  return jsonb_build_object('ok', true, 'status', (select status from titulos_pagar where id = g.titulo_id));
end $$;
revoke execute on function public.pagar_estornar_pagamento(uuid, text) from public, anon;
grant execute on function public.pagar_estornar_pagamento(uuid, text) to authenticated;

-- 7) Cancelar despesa (sem pagamentos ativos; fora de borderô)
create or replace function public.pagar_cancelar(p_titulo uuid, p_motivo text) returns jsonb
language plpgsql security definer set search_path to 'public' as $$
declare t record;
begin
  select * into t from titulos_pagar where id = p_titulo for update;
  if not found or not t.controle_pagamentos then raise exception 'Título não encontrado no Contas a Pagar.'; end if;
  if not pagar_pode_operar(t.empresa_id) then raise exception 'Sem permissão para cancelar.'; end if;
  if t.status = 'Cancelado' then raise exception 'Título já cancelado.'; end if;
  if coalesce(trim(p_motivo),'') = '' then raise exception 'Informe o motivo do cancelamento.'; end if;
  if exists (select 1 from pagar_pagamentos where titulo_id = p_titulo and not estornado) then
    raise exception 'Há pagamentos registrados: estorne-os antes de cancelar.'; end if;
  if exists (select 1 from bordero_itens where titulo_pagar_id = p_titulo) then
    raise exception 'O título está em um borderô: remova-o do borderô antes de cancelar.'; end if;
  perform set_config('nexa.interno','1',true);
  update titulos_pagar set cancelado_em = now(), cancelado_por = auth.uid(), cancelamento_motivo = trim(p_motivo)
   where id = p_titulo;
  perform pagar_recalcular(p_titulo);
  insert into logs(empresa_id, usuario_id, acao, detalhe)
  values (t.empresa_id, auth.uid(), 'Contas a Pagar — cancelamento', t.fornecedor||' — '||trim(p_motivo));
  return jsonb_build_object('ok', true);
end $$;
revoke execute on function public.pagar_cancelar(uuid, text) from public, anon;
grant execute on function public.pagar_cancelar(uuid, text) to authenticated;
