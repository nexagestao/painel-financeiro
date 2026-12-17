-- Ajustes da previsão de faturamento do Contas a Receber, compartilhados entre os usuários da empresa.
-- cfg = {"venc": {"AAAA-MM": {"05": valor, ..., "outros": valor}}, "pct": {"AAAA-MM": percentual}}. Sem ajuste vale a média dos
-- 3 últimos meses por vencimento e 100%. A tela calcula o recebimento provável a partir daqui.
create table if not exists public.receber_previsao_config (
  empresa_id uuid primary key references public.empresas(id) on delete cascade,
  cfg jsonb not null default '{}'::jsonb,
  atualizado_em timestamptz not null default now(),
  atualizado_por uuid default auth.uid()
);
comment on table public.receber_previsao_config is 'Ajustes da previsão de faturamento (faturamento por vencimento e % provável por mês) do Contas a Receber.';
alter table public.receber_previsao_config enable row level security;
drop policy if exists receber_previsao_config_ler on public.receber_previsao_config;
create policy receber_previsao_config_ler on public.receber_previsao_config for select to authenticated
  using (empresa_id in (select empresas_do_usuario()));
-- só quem opera o financeiro da empresa grava (mesma regra do Contas a Pagar)
drop policy if exists receber_previsao_config_gravar on public.receber_previsao_config;
create policy receber_previsao_config_gravar on public.receber_previsao_config for all to authenticated
  using (pagar_pode_operar(empresa_id))
  with check (pagar_pode_operar(empresa_id));
