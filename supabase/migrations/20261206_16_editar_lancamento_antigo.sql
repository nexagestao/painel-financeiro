-- ===== Contas a Pagar: edição dos lançamentos antigos (antes do controle de pagamentos) =====
-- Decisão de 06/12/2026: meses anteriores podem ter os DADOS corrigidos (descrição, fornecedor,
-- categoria, departamento, NF, placa, cooperativa, voluntário, associado, responsável, link e
-- observação). Data de vencimento, data e valor pagos, situação e valores NUNCA mudam por aqui.
-- Cada edição fica no histórico (auditoria), com o antes e o depois.
create or replace function public.pagar_editar_antigo(p_id uuid, p jsonb)
returns jsonb language plpgsql security definer set search_path to 'public' as $$
declare v_old titulos_pagar; v_new titulos_pagar; v_dep uuid; v_conta text;
begin
  select * into v_old from titulos_pagar where id = p_id for update;
  if not found then raise exception 'Lançamento não encontrado.'; end if;
  if not pagar_pode_operar(v_old.empresa_id) then raise exception 'Sem permissão para editar.'; end if;
  if v_old.controle_pagamentos then raise exception 'Esta despesa é do controle de pagamentos: edite pelo cadastro normal.'; end if;
  if v_old.status = 'Cancelado' then raise exception 'Lançamento cancelado não pode ser editado.'; end if;
  if nullif(trim(p->>'fornecedor'),'') is null then raise exception 'Informe o fornecedor.'; end if;

  v_conta := nullif(trim(p->>'conta_codigo'),'');
  if v_conta is not null and not exists (select 1 from plano_contas c where c.codigo = v_conta and (c.empresa_id = v_old.empresa_id or c.empresa_id is null)) then
    raise exception 'Categoria % não existe no plano de contas.', v_conta;
  end if;
  v_dep := nullif(p->>'departamento_id','')::uuid;
  if v_dep is not null and not exists (select 1 from departamentos d where d.id = v_dep and d.empresa_id = v_old.empresa_id) then
    raise exception 'Departamento inválido.';
  end if;

  update titulos_pagar set
    fornecedor = trim(p->>'fornecedor'),
    descricao = nullif(trim(p->>'descricao'),''),
    conta_codigo = v_conta,
    departamento_id = v_dep,
    centro = coalesce((select d.nome from departamentos d where d.id = v_dep), centro),
    nota_fiscal = nullif(trim(p->>'nota_fiscal'),''),
    placa = nullif(regexp_replace(upper(coalesce(p->>'placa','')),'[^A-Z0-9]','','g'),''),
    cooperativa = nullif(trim(p->>'cooperativa'),''),
    voluntario = nullif(trim(p->>'voluntario'),''),
    associado = nullif(trim(p->>'associado'),''),
    responsavel = nullif(trim(p->>'responsavel'),''),
    anexo_url = nullif(trim(p->>'anexo_url'),''),
    observacao = nullif(trim(p->>'observacao'),''),
    updated_by = auth.uid()
  where id = p_id
  returning * into v_new;

  if to_jsonb(v_old) - 'updated_at' - 'updated_by' <> to_jsonb(v_new) - 'updated_at' - 'updated_by' then
    insert into auditoria(empresa_id, tabela, registro_id, acao, antes, depois)
    values (v_old.empresa_id, 'titulos_pagar', p_id, 'UPDATE', to_jsonb(v_old), to_jsonb(v_new));
  end if;
  return jsonb_build_object('ok', true, 'id', p_id);
end $$;
revoke all on function public.pagar_editar_antigo(uuid, jsonb) from public, anon;
grant execute on function public.pagar_editar_antigo(uuid, jsonb) to authenticated;
