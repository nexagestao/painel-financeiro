-- ===== Fase 0 da auditoria: permissões no banco e trava de título pago =====

-- 1) Contas bancárias e saldos: só administrador grava (antes qualquer usuário da empresa).
drop policy if exists contas_bancarias_insert on public.contas_bancarias;
drop policy if exists contas_bancarias_update on public.contas_bancarias;
create policy contas_bancarias_insert on public.contas_bancarias for insert to authenticated
  with check (is_admin() and empresa_id in (select empresas_do_usuario()));
create policy contas_bancarias_update on public.contas_bancarias for update to authenticated
  using (is_admin() and empresa_id in (select empresas_do_usuario()))
  with check (is_admin() and empresa_id in (select empresas_do_usuario()));

drop policy if exists saldos_bancarios_insert on public.saldos_bancarios;
drop policy if exists saldos_bancarios_update on public.saldos_bancarios;
create policy saldos_bancarios_insert on public.saldos_bancarios for insert to authenticated
  with check (is_admin() and empresa_id in (select empresas_do_usuario()));
create policy saldos_bancarios_update on public.saldos_bancarios for update to authenticated
  using (is_admin() and empresa_id in (select empresas_do_usuario()))
  with check (is_admin() and empresa_id in (select empresas_do_usuario()));

-- 2) Contas a Receber: a tela não grava (vem da planilha pela sincronização, que é função do sistema).
drop policy if exists titulos_receber_insert on public.titulos_receber;
drop policy if exists titulos_receber_update on public.titulos_receber;
create policy titulos_receber_insert on public.titulos_receber for insert to authenticated
  with check (is_admin() and empresa_id in (select empresas_do_usuario()));
create policy titulos_receber_update on public.titulos_receber for update to authenticated
  using (is_admin() and empresa_id in (select empresas_do_usuario()))
  with check (is_admin() and empresa_id in (select empresas_do_usuario()));

-- 3) Borderô: só quem opera (Administrador e Financeiro, como na tela) e só usuário logado.
create or replace function public.pode_operar_bordero() returns boolean
language sql stable security definer set search_path to 'public' as $$
  select exists (select 1 from usuarios where id = auth.uid() and ativo and perfil_id in ('admin','financeiro'));
$$;
revoke all on function public.pode_operar_bordero() from public, anon;
grant execute on function public.pode_operar_bordero() to authenticated;
do $$ declare t text; begin
  foreach t in array array['borderos','bordero_itens'] loop
    execute format('drop policy if exists %1$s_select on public.%1$s', t);
    execute format('drop policy if exists %1$s_insert on public.%1$s', t);
    execute format('drop policy if exists %1$s_update on public.%1$s', t);
    execute format('drop policy if exists %1$s_delete on public.%1$s', t);
    execute format('create policy %1$s_select on public.%1$s for select to authenticated using (empresa_id in (select empresas_do_usuario()))', t);
    execute format('create policy %1$s_insert on public.%1$s for insert to authenticated with check (pode_operar_bordero() and empresa_id in (select empresas_do_usuario()))', t);
    execute format('create policy %1$s_update on public.%1$s for update to authenticated using (pode_operar_bordero() and empresa_id in (select empresas_do_usuario())) with check (pode_operar_bordero() and empresa_id in (select empresas_do_usuario()))', t);
    execute format('create policy %1$s_delete on public.%1$s for delete to authenticated using (pode_operar_bordero() and empresa_id in (select empresas_do_usuario()))', t);
  end loop;
end $$;

-- 4) Log das sincronizações: só administrador lê.
drop policy if exists sync_log_read on public.sync_log;
create policy sync_log_read on public.sync_log for select to authenticated using (is_admin());

-- 5) Funções auxiliares do Drive com search_path fixo.
alter function public.drive__norm(text) set search_path = public;
alter function public.drive__palavras(text) set search_path = public;
alter function public.drive__forn_ok(text, text) set search_path = public;
alter function public.drive__ler_nome(text) set search_path = public;

-- 6) Título PAGO do Contas a Pagar: vencimento e valor previsto ficam travados.
--    Dados cadastrais (descrição, fornecedor, categoria, departamento, placa, cooperativa,
--    documentação, observação...) continuam editáveis. Para corrigir valor ou data de
--    uma despesa paga: estorne o pagamento (com motivo) e registre de novo.
create or replace function public.titulo_pagar_trava_pago() returns trigger
language plpgsql security definer set search_path to 'public' as $$
begin
  if old.controle_pagamentos and old.status = 'Pago'
     and (new.vencimento is distinct from old.vencimento or new.valor_previsto is distinct from old.valor_previsto) then
    raise exception 'Despesa paga: vencimento e valor não podem ser alterados. Para corrigir, estorne o pagamento e registre de novo.';
  end if;
  return new;
end $$;
revoke all on function public.titulo_pagar_trava_pago() from public, anon, authenticated;
drop trigger if exists titulos_pagar_trava_pago on public.titulos_pagar;
create trigger titulos_pagar_trava_pago before update on public.titulos_pagar
  for each row execute function titulo_pagar_trava_pago();
