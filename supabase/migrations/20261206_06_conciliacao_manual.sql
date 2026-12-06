-- ===== Conciliação manual (sem OFX) =====
-- O pagamento pode ser marcado como conferido no banco no momento da baixa ou
-- depois, na tela de Conciliação. O OFX continua opcional: se for importado,
-- a linha do extrato casa com o pagamento normalmente.
alter table public.pagar_pagamentos
  add column if not exists conciliado_manual boolean not null default false,
  add column if not exists conciliado_manual_em timestamptz,
  add column if not exists conciliado_manual_por uuid;

create or replace function public.conc_marcar_pagamento(p_pagamento uuid, p_conciliado boolean, p_conta uuid default null, p_data date default null)
returns jsonb language plpgsql security definer set search_path to 'public' as $$
declare g record; v_conta uuid; v_data date;
begin
  select * into g from pagar_pagamentos where id = p_pagamento for update;
  if not found then raise exception 'Pagamento não encontrado.'; end if;
  if not pagar_pode_operar(g.empresa_id) then raise exception 'Sem permissão para conciliar.'; end if;
  if g.estornado then raise exception 'Pagamento estornado não pode ser conciliado.'; end if;
  if not p_conciliado then
    update pagar_pagamentos set conciliado_manual = false, conciliado_manual_em = null, conciliado_manual_por = null where id = g.id;
    return jsonb_build_object('ok', true);
  end if;
  v_conta := coalesce(p_conta, g.conta_bancaria_id);
  v_data := coalesce(p_data, g.data_pagamento);
  if v_conta is null then raise exception 'Informe a conta bancária de onde saiu o pagamento.'; end if;
  if not exists (select 1 from contas_bancarias where id = v_conta and empresa_id = g.empresa_id) then raise exception 'Conta bancária inválida.'; end if;
  if v_data > current_date then raise exception 'A data do pagamento não pode ser futura.'; end if;
  if g.extrato_id is not null and (v_conta <> g.conta_bancaria_id or v_data <> g.data_pagamento) then
    raise exception 'Pagamento já conciliado pelo extrato: desfaça na conciliação para mudar data ou conta.'; end if;
  update pagar_pagamentos set conciliado_manual = true, conciliado_manual_em = now(), conciliado_manual_por = auth.uid(),
    conta_bancaria_id = v_conta, data_pagamento = v_data,
    observacao = case when g.conta_bancaria_id is distinct from v_conta or g.data_pagamento <> v_data
      then concat_ws(' | ', nullif(g.observacao,''), 'Data/conta conferidas na conciliação (antes: '||to_char(g.data_pagamento,'DD/MM/YYYY')||case when g.conta_bancaria_id is null then ', sem conta' else '' end||')')
      else g.observacao end
   where id = g.id;
  perform pagar_recalcular(g.titulo_id);
  return jsonb_build_object('ok', true);
end $$;
revoke execute on function public.conc_marcar_pagamento(uuid, boolean, uuid, date) from public, anon;
grant execute on function public.conc_marcar_pagamento(uuid, boolean, uuid, date) to authenticated;
