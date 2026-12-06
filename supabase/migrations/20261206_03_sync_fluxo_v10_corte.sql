-- Virada do Contas a Pagar (Agibens) em 01/12/2026: a partir dessa data as despesas
-- são lançadas, baixadas e conciliadas no sistema. A sincronização da planilha
-- Fluxo v10 continua alimentando recebimentos e saldos, mas no Contas a Pagar só
-- toca títulos legados (controle_pagamentos = false) com vencimento ANTES do corte.
create or replace function public.sync_fluxo_v10(p_token text, p jsonb)
 returns jsonb
 language plpgsql
 security definer
 set search_path to 'public'
as $function$
declare
  v_emp uuid := 'afa74427-da67-4f1b-9789-bd8d7937284e';
  v_corte date := date '2026-12-01';
  n_pago int; n_del int; n_ins int; n_keep int; n_rdel int; n_rins int; n_sal int; n_ign int; res jsonb;
begin
  if not exists (select 1 from sync_tokens where nome='fluxo_v10' and token_hash = encode(sha256(convert_to(p_token,'UTF8')),'hex')) then
    raise exception 'token invalido';
  end if;
  if jsonb_array_length(coalesce(p->'pagar','[]')) < 5 or jsonb_array_length(coalesce(p->'receber','[]')) < 1 then
    raise exception 'payload incompleto (pagar=% receber=%) - nada alterado', jsonb_array_length(coalesce(p->'pagar','[]')), jsonb_array_length(coalesce(p->'receber','[]'));
  end if;

  with x as (select upper(trim(j->>'fornecedor')) f, (j->>'vencimento')::date v, (j->>'valor')::numeric val from jsonb_array_elements(p->'pagos') j)
  update titulos_pagar t set status='Pago', pagamento=x.v, valor_pago=x.val,
         observacao='Agenda de Pagamentos (Fluxo v10) - Pago (sync automatico)', updated_at=now()
  from x where t.empresa_id=v_emp and t.status='Em aberto' and t.observacao like 'Agenda de Pagamentos (Fluxo v10)%'
    and not t.controle_pagamentos and t.vencimento < v_corte
    and t.id in (select titulo_pagar_id from bordero_itens) and upper(trim(t.fornecedor))=x.f and t.vencimento=x.v;
  get diagnostics n_pago = row_count;

  delete from titulos_pagar where empresa_id=v_emp and status='Em aberto' and observacao like 'Agenda de Pagamentos (Fluxo v10)%'
    and not controle_pagamentos and vencimento < v_corte
    and id not in (select titulo_pagar_id from bordero_itens);
  get diagnostics n_del = row_count;

  insert into titulos_pagar (empresa_id,vencimento,fornecedor,descricao,conta_codigo,centro,valor_previsto,status,observacao)
  select v_emp, (j->>'vencimento')::date, j->>'fornecedor', j->>'descricao', j->>'conta_codigo', j->>'centro', (j->>'valor_previsto')::numeric, 'Em aberto', j->>'observacao'
  from jsonb_array_elements(p->'pagar') j
  where (j->>'vencimento')::date < v_corte
    and not exists (select 1 from titulos_pagar t where t.empresa_id=v_emp and t.status='Em aberto'
      and t.id in (select titulo_pagar_id from bordero_itens)
      and upper(trim(t.fornecedor))=upper(trim(j->>'fornecedor')) and t.vencimento=(j->>'vencimento')::date
      and t.valor_previsto=(j->>'valor_previsto')::numeric);
  get diagnostics n_ins = row_count;
  select count(*) into n_ign from jsonb_array_elements(p->'pagar') j where (j->>'vencimento')::date >= v_corte;
  n_keep := jsonb_array_length(p->'pagar') - n_ins - n_ign;

  delete from titulos_receber where empresa_id=v_emp and status='Em aberto' and cliente='Previsão de Recebimento (Fluxo v10)';
  get diagnostics n_rdel = row_count;
  insert into titulos_receber (empresa_id,vencimento,cliente,descricao,conta_codigo,valor_previsto,status)
  select v_emp, (j->>'vencimento')::date, 'Previsão de Recebimento (Fluxo v10)', 'Previsão diária de recebimentos da planilha 2026_Fluxo_de_Caixa_-_v10', '1.1.01', (j->>'valor_previsto')::numeric, 'Em aberto'
  from jsonb_array_elements(p->'receber') j;
  get diagnostics n_rins = row_count;

  n_sal := 0;
  if jsonb_array_length(coalesce(p->'saldos','[]')) > 0 then
    delete from saldos_bancarios where empresa_id=v_emp and data=(p->>'data')::date;
    insert into saldos_bancarios (empresa_id,conta_bancaria_id,data,saldo)
    select v_emp, (j->>'conta')::uuid, (p->>'data')::date, (j->>'saldo')::numeric from jsonb_array_elements(p->'saldos') j;
    get diagnostics n_sal = row_count;
  end if;

  res := jsonb_build_object('arquivo_modificado', p->>'modificado', 'borderos_baixados', n_pago, 'pagar_removidos', n_del,
     'pagar_inseridos', n_ins, 'pagar_ja_em_bordero', n_keep, 'pagar_ignorados_pos_corte', n_ign,
     'receber_removidos', n_rdel, 'receber_inseridos', n_rins,
     'saldos', n_sal, 'total_saldo', (select sum((j->>'saldo')::numeric) from jsonb_array_elements(p->'saldos') j),
     'avisos', p->'avisos');
  insert into sync_log (origem, resumo) values ('fluxo_v10', res);
  return res;
end $function$;
