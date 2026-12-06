-- ===== Conciliação bancária — Etapa 1: importação de OFX e casamento com o Contas a Pagar =====
-- Escopo: Agibens, lançamentos a partir de 01/12/2026. Entradas só são registradas
-- (Contas a Receber continua na planilha). Nada existente é removido.

-- Histórico de importações: reaproveita "importacoes" com dados do extrato
alter table public.importacoes
  add column if not exists conta_bancaria_id uuid references public.contas_bancarias(id),
  add column if not exists saldo_final numeric(14,2),
  add column if not exists data_saldo date;

-- Identificação da conta no arquivo OFX (preenchida na 1ª importação)
alter table public.contas_bancarias add column if not exists ofx_acctid text;

-- Linhas do extrato bancário
create table public.extrato_lancamentos (
  id uuid primary key default gen_random_uuid(),
  empresa_id uuid not null references public.empresas(id),
  conta_bancaria_id uuid not null references public.contas_bancarias(id),
  importacao_id uuid references public.importacoes(id),
  data date not null,
  valor numeric(14,2) not null check (valor <> 0),        -- negativo = saída
  historico text,
  documento text,
  tipo_ofx text,
  fitid text,
  chave text not null,                                     -- evita importar a mesma linha duas vezes
  status text not null default 'pendente' check (status in ('pendente','conciliado','ignorado')),
  observacao text,
  conciliado_em timestamptz, conciliado_por uuid,
  created_at timestamptz not null default now(), created_by uuid default auth.uid(),
  unique (conta_bancaria_id, chave)
);
create index extrato_lanc_emp_data_idx on public.extrato_lancamentos(empresa_id, data);
alter table public.extrato_lancamentos enable row level security;
create policy extrato_lancamentos_admin_select on public.extrato_lancamentos for select to authenticated
  using (is_admin() and empresa_id in (select empresas_do_usuario()));
-- sem políticas de escrita: só pelas funções conc_*

-- Vínculo pagamento → linha do extrato (uma linha pode quitar vários pagamentos)
alter table public.pagar_pagamentos
  add column if not exists extrato_id uuid references public.extrato_lancamentos(id);
create index if not exists pagar_pagamentos_extrato_idx on public.pagar_pagamentos(extrato_id);

create trigger aud_extrato_lancamentos after insert or update or delete on public.extrato_lancamentos
  for each row execute function auditar();

-- ---------- Vincula pagamentos a uma linha (uso interno) ----------
-- Ajusta data e conta do pagamento para as do banco (regime de caixa) e
-- marca a linha como conciliada quando os valores fecham.
create or replace function public.conc__vincular(p_linha uuid, p_pagtos uuid[], p_auto boolean)
returns void language plpgsql security definer set search_path to 'public' as $$
declare l record; g record; v_soma numeric := 0;
begin
  select * into l from extrato_lancamentos where id = p_linha for update;
  if l.status <> 'pendente' then raise exception 'Linha do extrato já tratada.'; end if;
  if l.valor >= 0 then raise exception 'Só saídas são vinculadas a pagamentos.'; end if;
  for g in select * from pagar_pagamentos where id = any(p_pagtos) for update loop
    if g.empresa_id <> l.empresa_id then raise exception 'Pagamento de outra empresa.'; end if;
    if g.estornado then raise exception 'Pagamento estornado não pode ser conciliado.'; end if;
    if g.extrato_id is not null then raise exception 'Pagamento já conciliado com outra linha do extrato.'; end if;
    if g.conta_bancaria_id is not null and g.conta_bancaria_id <> l.conta_bancaria_id then
      raise exception 'O pagamento foi registrado em outra conta bancária.'; end if;
    v_soma := v_soma + g.valor_total;
  end loop;
  if abs(v_soma - (-l.valor)) > 0.005 then
    raise exception 'A soma dos pagamentos (R$ %) não bate com a saída do extrato (R$ %).',
      to_char(v_soma,'FM999G999G990D00'), to_char(-l.valor,'FM999G999G990D00');
  end if;
  for g in select * from pagar_pagamentos where id = any(p_pagtos) loop
    update pagar_pagamentos set extrato_id = l.id, conta_bancaria_id = l.conta_bancaria_id, data_pagamento = l.data,
      observacao = case when g.data_pagamento <> l.data or g.conta_bancaria_id is null
        then concat_ws(' | ', nullif(g.observacao,''), 'Data/conta ajustadas pela conciliação (antes: '||to_char(g.data_pagamento,'DD/MM/YYYY')||case when g.conta_bancaria_id is null then ', sem conta' else '' end||')')
        else g.observacao end
     where id = g.id;
    perform pagar_recalcular(g.titulo_id);
  end loop;
  update extrato_lancamentos set status = 'conciliado', conciliado_em = now(), conciliado_por = auth.uid(),
    observacao = case when p_auto then 'Conciliado automaticamente' else observacao end
   where id = l.id;
end $$;
revoke execute on function public.conc__vincular(uuid, uuid[], boolean) from public, anon, authenticated;

-- ---------- Casamento automático ----------
-- Saída do extrato ↔ pagamento ainda não conciliado, mesmo valor total, mesma conta
-- (±3 dias) ou pagamento sem conta (±5 dias). Só vincula quando o par é único dos dois lados.
create or replace function public.conc_casar_auto(p_empresa uuid) returns integer
language plpgsql security definer set search_path to 'public' as $$
declare l record; v_pg uuid; n int := 0; v_qtd int;
begin
  if not pagar_pode_operar(p_empresa) then raise exception 'Sem permissão para conciliar.'; end if;
  for l in select * from extrato_lancamentos where empresa_id = p_empresa and status = 'pendente' and valor < 0 order by data loop
    select count(*), min(g.id::text)::uuid into v_qtd, v_pg from pagar_pagamentos g
     where g.empresa_id = p_empresa and not g.estornado and g.extrato_id is null
       and abs(g.valor_total + l.valor) < 0.005
       and ((g.conta_bancaria_id = l.conta_bancaria_id and abs(g.data_pagamento - l.data) <= 3)
         or (g.conta_bancaria_id is null and abs(g.data_pagamento - l.data) <= 5));
    if v_qtd <> 1 then continue; end if;
    -- o pagamento não pode servir para outra linha pendente
    select count(*) into v_qtd from extrato_lancamentos x, pagar_pagamentos g
     where g.id = v_pg and x.empresa_id = p_empresa and x.status = 'pendente' and x.valor < 0
       and abs(g.valor_total + x.valor) < 0.005
       and ((g.conta_bancaria_id = x.conta_bancaria_id and abs(g.data_pagamento - x.data) <= 3)
         or (g.conta_bancaria_id is null and abs(g.data_pagamento - x.data) <= 5));
    if v_qtd <> 1 then continue; end if;
    perform conc__vincular(l.id, array[v_pg], true);
    n := n + 1;
  end loop;
  return n;
end $$;
revoke execute on function public.conc_casar_auto(uuid) from public, anon;
grant execute on function public.conc_casar_auto(uuid) to authenticated;

-- ---------- Importar extrato (OFX já lido no navegador) ----------
create or replace function public.conc_importar(p jsonb) returns jsonb
language plpgsql security definer set search_path to 'public' as $$
declare
  v_conta uuid := (p->>'conta_bancaria_id')::uuid; c record; v_imp uuid;
  v_corte date := date '2026-12-01'; n_novos int; n_total int; n_antes int; n_auto int;
  v_acct text := nullif(trim(p->>'acctid'),'');
begin
  select * into c from contas_bancarias where id = v_conta;
  if not found then raise exception 'Conta bancária não encontrada.'; end if;
  if not pagar_pode_operar(c.empresa_id) then raise exception 'Sem permissão para importar extratos.'; end if;
  if jsonb_typeof(p->'linhas') <> 'array' then raise exception 'Arquivo sem lançamentos.'; end if;
  if v_acct is not null and c.ofx_acctid is not null and c.ofx_acctid <> v_acct
     and coalesce((p->>'forcar')::boolean,false) = false then
    raise exception 'Este arquivo é da conta % e não da conta escolhida (%). Confira a conta.', v_acct, c.ofx_acctid;
  end if;
  if v_acct is not null and c.ofx_acctid is null then
    update contas_bancarias set ofx_acctid = v_acct where id = v_conta;
  end if;

  select count(*) filter (where (j->>'data')::date < v_corte), count(*) into n_antes, n_total
    from jsonb_array_elements(p->'linhas') j;

  insert into importacoes(empresa_id, arquivo, abas, status, usuario_id, conta_bancaria_id, saldo_final, data_saldo)
  values (c.empresa_id, coalesce(nullif(p->>'arquivo',''),'extrato.ofx'), 'Extrato OFX — '||c.banco||' '||c.nome, 'Concluída',
          auth.uid(), v_conta, nullif(p->>'saldo','')::numeric, nullif(p->>'data_saldo','')::date)
  returning id into v_imp;

  insert into extrato_lancamentos(empresa_id, conta_bancaria_id, importacao_id, data, valor, historico, documento, tipo_ofx, fitid, chave)
  select c.empresa_id, v_conta, v_imp, (j->>'data')::date, round((j->>'valor')::numeric,2),
         nullif(trim(j->>'historico'),''), nullif(trim(j->>'documento'),''), nullif(j->>'tipo',''), nullif(j->>'fitid',''), j->>'chave'
    from jsonb_array_elements(p->'linhas') j
   where (j->>'data')::date >= v_corte and coalesce((j->>'valor')::numeric,0) <> 0 and coalesce(j->>'chave','') <> ''
  on conflict (conta_bancaria_id, chave) do nothing;
  get diagnostics n_novos = row_count;

  update importacoes set novos = n_novos, rejeitados = n_total - n_antes - n_novos where id = v_imp;
  n_auto := conc_casar_auto(c.empresa_id);
  insert into logs(empresa_id, usuario_id, acao, detalhe)
  values (c.empresa_id, auth.uid(), 'Conciliação — importação de extrato',
          c.banco||' '||c.nome||': '||n_novos||' novas, '||(n_total-n_antes-n_novos)||' já importadas, '||n_auto||' conciliadas automaticamente');
  return jsonb_build_object('ok', true, 'importacao_id', v_imp, 'novos', n_novos, 'duplicados', n_total - n_antes - n_novos,
                            'antes_corte', n_antes, 'conciliados_auto', n_auto);
end $$;
revoke execute on function public.conc_importar(jsonb) from public, anon;
grant execute on function public.conc_importar(jsonb) to authenticated;

-- ---------- Ações manuais ----------
create or replace function public.conc_vincular(p_linha uuid, p_pagamentos uuid[]) returns jsonb
language plpgsql security definer set search_path to 'public' as $$
declare v_emp uuid;
begin
  select empresa_id into v_emp from extrato_lancamentos where id = p_linha;
  if v_emp is null then raise exception 'Linha do extrato não encontrada.'; end if;
  if not pagar_pode_operar(v_emp) then raise exception 'Sem permissão para conciliar.'; end if;
  if coalesce(array_length(p_pagamentos,1),0) = 0 then raise exception 'Escolha ao menos um pagamento.'; end if;
  perform conc__vincular(p_linha, p_pagamentos, false);
  return jsonb_build_object('ok', true);
end $$;
revoke execute on function public.conc_vincular(uuid, uuid[]) from public, anon;
grant execute on function public.conc_vincular(uuid, uuid[]) to authenticated;

-- Baixa um título em aberto usando a saída do extrato (data, conta e valor do banco) e já concilia.
create or replace function public.conc_baixar_titulo(p_linha uuid, p_titulo uuid) returns jsonb
language plpgsql security definer set search_path to 'public' as $$
declare l record; r jsonb;
begin
  select * into l from extrato_lancamentos where id = p_linha for update;
  if not found then raise exception 'Linha do extrato não encontrada.'; end if;
  if not pagar_pode_operar(l.empresa_id) then raise exception 'Sem permissão para conciliar.'; end if;
  if l.status <> 'pendente' or l.valor >= 0 then raise exception 'Linha do extrato já tratada ou não é saída.'; end if;
  if not exists (select 1 from titulos_pagar where id = p_titulo and empresa_id = l.empresa_id) then
    raise exception 'Título de outra empresa.'; end if;
  r := pagar_registrar_pagamento(jsonb_build_object('titulo_id', p_titulo, 'data_pagamento', l.data,
         'valor_principal', -l.valor, 'conta_bancaria_id', l.conta_bancaria_id, 'origem', 'conciliacao',
         'observacao', 'Baixa pela conciliação: '||coalesce(l.historico,''), 'chave_idempotencia', l.id));
  perform conc__vincular(l.id, array[(r->>'pagamento_id')::uuid], false);
  return jsonb_build_object('ok', true, 'pagamento_id', r->>'pagamento_id');
end $$;
revoke execute on function public.conc_baixar_titulo(uuid, uuid) from public, anon;
grant execute on function public.conc_baixar_titulo(uuid, uuid) to authenticated;

create or replace function public.conc_desvincular(p_linha uuid) returns jsonb
language plpgsql security definer set search_path to 'public' as $$
declare l record;
begin
  select * into l from extrato_lancamentos where id = p_linha for update;
  if not found then raise exception 'Linha do extrato não encontrada.'; end if;
  if not pagar_pode_operar(l.empresa_id) then raise exception 'Sem permissão para conciliar.'; end if;
  update pagar_pagamentos set extrato_id = null where extrato_id = l.id;
  update extrato_lancamentos set status = 'pendente', conciliado_em = null, conciliado_por = null, observacao = null where id = l.id;
  return jsonb_build_object('ok', true);
end $$;
revoke execute on function public.conc_desvincular(uuid) from public, anon;
grant execute on function public.conc_desvincular(uuid) to authenticated;

create or replace function public.conc_ignorar(p_linha uuid, p_motivo text) returns jsonb
language plpgsql security definer set search_path to 'public' as $$
declare l record;
begin
  select * into l from extrato_lancamentos where id = p_linha for update;
  if not found then raise exception 'Linha do extrato não encontrada.'; end if;
  if not pagar_pode_operar(l.empresa_id) then raise exception 'Sem permissão para conciliar.'; end if;
  if l.status <> 'pendente' then raise exception 'Linha do extrato já tratada.'; end if;
  if coalesce(trim(p_motivo),'') = '' then raise exception 'Informe o motivo.'; end if;
  update extrato_lancamentos set status = 'ignorado', observacao = trim(p_motivo), conciliado_em = now(), conciliado_por = auth.uid()
   where id = l.id;
  return jsonb_build_object('ok', true);
end $$;
revoke execute on function public.conc_ignorar(uuid, text) from public, anon;
grant execute on function public.conc_ignorar(uuid, text) to authenticated;
