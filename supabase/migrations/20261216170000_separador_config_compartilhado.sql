-- Ajustes do Separador de Boletos compartilhados entre os usuários da empresa
create table if not exists public.separador_config (
  empresa_id uuid primary key references public.empresas(id) on delete cascade,
  cfg jsonb not null default '{}'::jsonb,
  atualizado_em timestamptz not null default now(),
  atualizado_por uuid default auth.uid()
);
comment on table public.separador_config is 'Ajustes do Separador de Boletos compartilhados entre os usuários da empresa (WhatsApp dos consultores, nomes, ativos, % de ganhos).';
alter table public.separador_config enable row level security;
create policy separador_config_empresa on public.separador_config for all to authenticated
  using (empresa_id in (select empresas_do_usuario()))
  with check (empresa_id in (select empresas_do_usuario()));
