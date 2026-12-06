-- Etapa 0: segurança. Nada é apagado.
create schema if not exists backup;
revoke all on schema backup from public, anon, authenticated;

alter table public.bkp_titulos_pagar_20261125   set schema backup;
alter table public.bkp_titulos_receber_20261125 set schema backup;
alter table public.bkp_titulos_pagar_20261203   set schema backup;
alter table public.bkp_titulos_receber_20261203 set schema backup;
alter table public.bkp_saldos_bancarios_20261203 set schema backup;

do $$ declare t text; begin
  for t in select tablename from pg_tables where schemaname='backup' loop
    execute format('revoke all on backup.%I from public, anon, authenticated', t);
    execute format('alter table backup.%I enable row level security', t);
  end loop;
end $$;

-- funções de trigger não precisam ser chamáveis pela API
revoke execute on function public.bordero_item_check() from public, anon, authenticated;
revoke execute on function public.bordero_set_numero() from public, anon, authenticated;

-- logs passa a ser somente inserção/leitura (trilha confiável); exclusão continua só admin
drop policy if exists logs_update on public.logs;
