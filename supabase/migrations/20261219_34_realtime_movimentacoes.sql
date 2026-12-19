-- Reports e telas de resumo atualizados conforme as movimentações (pedido da Gabi, 19/12/2026).
-- Publica no Supabase Realtime as tabelas que mudam o caixa, a DRE e os borderôs.
-- O painel assina as mudanças da empresa aberta (filtro empresa_id) e recarrega os dados.
-- O Realtime respeita o RLS: cada usuário só recebe aviso das empresas que já pode ler.
-- Não muda dado nenhum. Para desfazer: alter publication supabase_realtime drop table <tabela>;
do $$
declare t text;
begin
  if not exists (select 1 from pg_publication where pubname = 'supabase_realtime') then
    create publication supabase_realtime;
  end if;
  foreach t in array array['titulos_pagar','pagar_pagamentos','titulos_receber','saldos_bancarios',
                           'extrato_lancamentos','borderos','bordero_itens','contas_bancarias'] loop
    if not exists (select 1 from pg_publication_tables where pubname = 'supabase_realtime' and schemaname = 'public' and tablename = t) then
      execute format('alter publication supabase_realtime add table public.%I', t);
    end if;
  end loop;
end $$;
