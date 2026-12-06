-- ===== Contas a Pagar — Etapa 1: estrutura (aditiva, nada é removido) =====

-- Fornecedores (cadastro restrito ao administrador: contém dados bancários/PIX)
create table public.fornecedores (
  id uuid primary key default gen_random_uuid(),
  empresa_id uuid not null references public.empresas(id),
  nome text not null,
  nome_normalizado text generated always as (upper(regexp_replace(trim(nome), '\s+', ' ', 'g'))) stored,
  documento text,
  pix_tipo text,
  pix_chave text,
  banco text, agencia text, conta text,
  observacao text,
  ativo boolean not null default true,
  created_at timestamptz not null default now(), created_by uuid default auth.uid(),
  updated_at timestamptz not null default now(), updated_by uuid,
  unique (empresa_id, nome_normalizado)
);
alter table public.fornecedores enable row level security;
create policy fornecedores_admin on public.fornecedores for all to authenticated
  using (is_admin() and empresa_id in (select empresas_do_usuario()))
  with check (is_admin() and empresa_id in (select empresas_do_usuario()));

-- Departamentos (setor de origem da despesa)
create table public.departamentos (
  id uuid primary key default gen_random_uuid(),
  empresa_id uuid not null references public.empresas(id),
  nome text not null,
  ativo boolean not null default true,
  created_at timestamptz not null default now(), created_by uuid default auth.uid(),
  unique (empresa_id, nome)
);
alter table public.departamentos enable row level security;
create policy departamentos_select on public.departamentos for select to authenticated
  using (empresa_id in (select empresas_do_usuario()));
create policy departamentos_admin on public.departamentos for all to authenticated
  using (is_admin() and empresa_id in (select empresas_do_usuario()))
  with check (is_admin() and empresa_id in (select empresas_do_usuario()));

-- Séries de recorrência
create table public.pagar_series (
  id uuid primary key default gen_random_uuid(),
  empresa_id uuid not null references public.empresas(id),
  periodicidade text not null check (periodicidade in ('semanal','quinzenal','mensal','anual','personalizada')),
  intervalo_dias integer check (intervalo_dias is null or intervalo_dias > 0),
  data_inicio date not null,
  data_fim date,
  quantidade integer check (quantidade is null or quantidade between 1 and 120),
  created_at timestamptz not null default now(), created_by uuid default auth.uid()
);
alter table public.pagar_series enable row level security;
create policy pagar_series_select on public.pagar_series for select to authenticated
  using (empresa_id in (select empresas_do_usuario()));

-- Feriados (data prevista de pagamento = próximo dia útil)
create table public.feriados (
  data date primary key,
  descricao text
);
alter table public.feriados enable row level security;
create policy feriados_select on public.feriados for select to authenticated using (true);
create policy feriados_admin on public.feriados for all to authenticated using (is_admin()) with check (is_admin());

-- Novas colunas em titulos_pagar
alter table public.titulos_pagar
  add column controle_pagamentos boolean not null default false,
  add column origem text,
  add column fornecedor_id uuid references public.fornecedores(id),
  add column departamento_id uuid references public.departamentos(id),
  add column competencia_data date,
  add column nota_fiscal text,
  add column placa text,
  add column responsavel text,
  add column doc_situacao text check (doc_situacao in ('Pendente','Recebido','Não se aplica')),
  add column etapa text check (etapa in ('Aguardando NF','Aguardando data','Liberado p/ pagamento','Reservado')),
  add column serie_id uuid references public.pagar_series(id),
  add column parcela_num integer,
  add column parcela_total integer,
  add column cancelado_em timestamptz,
  add column cancelado_por uuid,
  add column cancelamento_motivo text,
  add column created_by uuid,
  add column updated_by uuid;
comment on column public.titulos_pagar.controle_pagamentos is 'true = título operado no novo Contas a Pagar: status/valor_pago/pagamento/juros/multa/desconto são derivados de pagar_pagamentos';
comment on column public.titulos_pagar.anexo_url is 'Link do documento (Google Drive)';
create index titulos_pagar_serie_idx on public.titulos_pagar(serie_id);
create index titulos_pagar_controle_idx on public.titulos_pagar(empresa_id, controle_pagamentos) where controle_pagamentos;

-- Pagamentos (baixas) — nunca apagados; correção por estorno
create table public.pagar_pagamentos (
  id uuid primary key default gen_random_uuid(),
  empresa_id uuid not null references public.empresas(id),
  titulo_id uuid not null references public.titulos_pagar(id) on delete restrict,
  data_pagamento date not null,
  valor_principal numeric(14,2) not null check (valor_principal >= 0),
  juros numeric(14,2) not null default 0 check (juros >= 0),
  multa numeric(14,2) not null default 0 check (multa >= 0),
  desconto numeric(14,2) not null default 0 check (desconto >= 0),
  valor_total numeric(14,2) generated always as (valor_principal + juros + multa - desconto) stored,
  conta_bancaria_id uuid references public.contas_bancarias(id),
  forma_pagamento text,
  comprovante_url text,
  observacao text,
  bordero_item_id uuid references public.bordero_itens(id) on delete set null,
  origem text not null default 'manual',
  chave_idempotencia uuid unique,
  estornado boolean not null default false,
  estornado_em timestamptz, estornado_por uuid, estorno_motivo text,
  created_at timestamptz not null default now(), created_by uuid default auth.uid(),
  check (valor_principal + juros + multa - desconto >= 0)
);
create index pagar_pagamentos_titulo_idx on public.pagar_pagamentos(titulo_id);
create index pagar_pagamentos_emp_data_idx on public.pagar_pagamentos(empresa_id, data_pagamento);
alter table public.pagar_pagamentos enable row level security;
create policy pagar_pagamentos_select on public.pagar_pagamentos for select to authenticated
  using (empresa_id in (select empresas_do_usuario()));
-- sem políticas de escrita: só pelas funções pagar_*

-- Auditoria (somente leitura para admin; gravada por trigger)
create table public.auditoria (
  id bigint generated always as identity primary key,
  empresa_id uuid,
  tabela text not null,
  registro_id uuid,
  acao text not null,
  antes jsonb, depois jsonb,
  usuario_id uuid default auth.uid(),
  quando timestamptz not null default now()
);
create index auditoria_registro_idx on public.auditoria(tabela, registro_id);
alter table public.auditoria enable row level security;
create policy auditoria_select on public.auditoria for select to authenticated
  using (is_admin() and empresa_id in (select empresas_do_usuario()));

create or replace function public.auditar() returns trigger
language plpgsql security definer set search_path to 'public' as $$
declare r jsonb; o jsonb;
begin
  if tg_op = 'DELETE' then o := to_jsonb(old); r := null;
  elsif tg_op = 'INSERT' then o := null; r := to_jsonb(new);
  else
    o := to_jsonb(old); r := to_jsonb(new);
    if o - 'updated_at' = r - 'updated_at' then return new; end if;
  end if;
  insert into auditoria(empresa_id, tabela, registro_id, acao, antes, depois)
  values (coalesce((r->>'empresa_id')::uuid,(o->>'empresa_id')::uuid), tg_table_name,
          coalesce((r->>'id')::uuid,(o->>'id')::uuid), tg_op, o, r);
  return coalesce(new, old);
end $$;
revoke execute on function public.auditar() from public, anon, authenticated;

create trigger aud_titulos_pagar_ins after insert on public.titulos_pagar
  for each row when (new.controle_pagamentos) execute function auditar();
create trigger aud_titulos_pagar_upd after update on public.titulos_pagar
  for each row when (new.controle_pagamentos or old.controle_pagamentos) execute function auditar();
create trigger aud_titulos_pagar_del after delete on public.titulos_pagar
  for each row when (old.controle_pagamentos) execute function auditar();
create trigger aud_pagar_pagamentos after insert or update or delete on public.pagar_pagamentos for each row execute function auditar();
create trigger aud_fornecedores after insert or update or delete on public.fornecedores for each row execute function auditar();
create trigger aud_departamentos after insert or update or delete on public.departamentos for each row execute function auditar();
