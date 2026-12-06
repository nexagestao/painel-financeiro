-- ===== Conciliação bancária — etapa 2: desde 01/08/2026, despesas antigas, transferências e fechamento diário =====
-- * Extratos passam a ser aceitos a partir de 01/08/2026 (antes: só a partir de 01/12).
-- * Importação guarda o período, o saldo inicial e o saldo final do arquivo, e RECUSA o arquivo
--   quando saldo inicial + movimento ≠ saldo final (arquivo incompleto ou lido errado).
-- * Grupos de conciliação (extrato_lancamentos.grupo): ligam linhas do extrato entre si ou a
--   despesas antigas (sem controle de pagamentos, ex.: relatório MGF):
--     pagamento     — saídas ↔ despesas antigas pagas (soma igual); a despesa ganha a conta bancária;
--     transferencia — saída numa conta ↔ entrada noutra conta própria (fora da DRE);
--     estorno       — envio devolvido pelo banco (saída ↔ entrada na mesma conta, soma zero);
--     aplicacao     — aplicação/resgate financeiro (fora da DRE).
--   Data e valor das despesas nunca mudam.
-- * Fechamento diário por conta (conc_fechamentos): saldo inicial do dia = saldo final do dia
--   anterior; dia fechado não recebe mais lançamentos de extrato sem ser reaberto (com motivo).

alter table public.importacoes
  add column if not exists saldo_inicial numeric(14,2),
  add column if not exists periodo_ini date,
  add column if not exists periodo_fim date;

alter table public.extrato_lancamentos
  add column if not exists saldo numeric(14,2),            -- saldo informado pelo banco após a linha (quando o arquivo traz)
  add column if not exists ordem integer,                   -- ordem da linha no arquivo
  add column if not exists grupo uuid,
  add column if not exists vinculo text;
alter table public.extrato_lancamentos drop constraint if exists extrato_lancamentos_vinculo_chk;
alter table public.extrato_lancamentos add constraint extrato_lancamentos_vinculo_chk
  check (vinculo is null or vinculo in ('pagamento','transferencia','estorno','aplicacao'));
create index if not exists extrato_lanc_grupo_idx on public.extrato_lancamentos(grupo);

alter table public.titulos_pagar add column if not exists conc_grupo uuid;
create index if not exists titulos_pagar_conc_grupo_idx on public.titulos_pagar(conc_grupo);

create table if not exists public.conc_fechamentos (
  id uuid primary key default gen_random_uuid(),
  empresa_id uuid not null references public.empresas(id),
  conta_bancaria_id uuid not null references public.contas_bancarias(id),
  data date not null,
  saldo_inicial numeric(14,2) not null, entradas numeric(14,2) not null, saidas numeric(14,2) not null,
  saldo_final numeric(14,2) not null, saldo_extrato numeric(14,2), diferenca numeric(14,2),
  justificativa text,
  fechado_em timestamptz not null default now(), fechado_por uuid default auth.uid(),
  unique (conta_bancaria_id, data)
);
alter table public.conc_fechamentos enable row level security;
drop policy if exists conc_fechamentos_admin_select on public.conc_fechamentos;
create policy conc_fechamentos_admin_select on public.conc_fechamentos for select to authenticated
  using (is_admin() and empresa_id in (select empresas_do_usuario()));
drop trigger if exists aud_conc_fechamentos on public.conc_fechamentos;
create trigger aud_conc_fechamentos after insert or update or delete on public.conc_fechamentos
  for each row execute function auditar();

-- ---------- Importar extrato (OFX, Excel Hinova ou PDF Itaú/Asaas — lido no navegador) ----------
create or replace function public.conc_importar(p jsonb) returns jsonb
language plpgsql security definer set search_path to 'public' as $$
declare
  v_conta uuid := (p->>'conta_bancaria_id')::uuid; c record; v_imp uuid;
  v_corte date := date '2026-08-01'; n_novos int; n_total int; n_antes int; n_auto int;
  v_acct text := nullif(trim(p->>'acctid'),'');
  v_si numeric := nullif(p->>'saldo_inicial','')::numeric; v_sf numeric := nullif(p->>'saldo','')::numeric;
  v_ini date := nullif(p->>'ini','')::date; v_fim date := nullif(p->>'fim','')::date;
  v_mov numeric; v_fech date; v_ant numeric;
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

  -- o arquivo tem de fechar: saldo inicial + movimento = saldo final
  select coalesce(sum(round((j->>'valor')::numeric,2)),0) into v_mov from jsonb_array_elements(p->'linhas') j;
  if v_si is not null and v_sf is not null and abs(v_si + v_mov - v_sf) > 0.005 then
    raise exception 'O extrato não fecha: saldo inicial R$ % + movimento R$ % ≠ saldo final R$ %. Confira se o arquivo está completo.',
      to_char(v_si,'FM999G999G990D00'), to_char(v_mov,'FM999G999G990D00'), to_char(v_sf,'FM999G999G990D00');
  end if;

  -- dia já fechado não recebe lançamento novo
  select min((j->>'data')::date) into v_fech from jsonb_array_elements(p->'linhas') j
   where exists (select 1 from conc_fechamentos f where f.conta_bancaria_id = v_conta and f.data = (j->>'data')::date)
     and not exists (select 1 from extrato_lancamentos e where e.conta_bancaria_id = v_conta and e.chave = j->>'chave');
  if v_fech is not null then
    raise exception 'O dia % desta conta já está fechado. Reabra o dia (com motivo) antes de importar lançamentos novos nele.', to_char(v_fech,'DD/MM/YYYY');
  end if;

  select count(*) filter (where (j->>'data')::date < v_corte), count(*) into n_antes, n_total
    from jsonb_array_elements(p->'linhas') j;

  insert into importacoes(empresa_id, arquivo, abas, status, usuario_id, conta_bancaria_id, saldo_final, data_saldo,
                          saldo_inicial, periodo_ini, periodo_fim)
  values (c.empresa_id, coalesce(nullif(p->>'arquivo',''),'extrato'), 'Extrato '||coalesce(nullif(p->>'formato',''),'OFX')||' — '||c.banco||' '||c.nome, 'Concluída',
          auth.uid(), v_conta, v_sf, coalesce(nullif(p->>'data_saldo','')::date, v_fim), v_si, v_ini, v_fim)
  returning id into v_imp;

  insert into extrato_lancamentos(empresa_id, conta_bancaria_id, importacao_id, data, valor, historico, documento, tipo_ofx, fitid, chave, saldo, ordem)
  select c.empresa_id, v_conta, v_imp, (j->>'data')::date, round((j->>'valor')::numeric,2),
         nullif(trim(j->>'historico'),''), nullif(trim(j->>'documento'),''), nullif(j->>'tipo',''), nullif(j->>'fitid',''), j->>'chave',
         nullif(j->>'saldo','')::numeric, nullif(j->>'ordem','')::int
    from jsonb_array_elements(p->'linhas') j
   where (j->>'data')::date >= v_corte and coalesce((j->>'valor')::numeric,0) <> 0 and coalesce(j->>'chave','') <> ''
  on conflict (conta_bancaria_id, chave) do nothing;
  get diagnostics n_novos = row_count;

  -- saldo de fim de mês vindo do extrato vira o saldo bancário oficial do mês (o anterior fica na auditoria)
  if v_sf is not null and v_fim is not null and v_fim = (date_trunc('month', v_fim) + interval '1 month - 1 day')::date then
    select saldo into v_ant from saldos_bancarios where conta_bancaria_id = v_conta and data = v_fim;
    if v_ant is distinct from v_sf then
      insert into saldos_bancarios(empresa_id, conta_bancaria_id, data, saldo) values (c.empresa_id, v_conta, v_fim, v_sf)
      on conflict (empresa_id, conta_bancaria_id, data) do update set saldo = excluded.saldo;
      insert into auditoria(empresa_id, tabela, registro_id, acao, antes, depois)
      values (c.empresa_id, 'saldos_bancarios', v_conta, 'UPDATE', jsonb_build_object('data', v_fim, 'saldo', v_ant),
              jsonb_build_object('data', v_fim, 'saldo', v_sf, 'origem', 'extrato '||coalesce(p->>'arquivo','')));
    end if;
  end if;
  if v_si is not null and v_ini is not null and extract(day from v_ini) = 1 then
    select saldo into v_ant from saldos_bancarios where conta_bancaria_id = v_conta and data = v_ini - 1;
    if v_ant is distinct from v_si then
      insert into saldos_bancarios(empresa_id, conta_bancaria_id, data, saldo) values (c.empresa_id, v_conta, v_ini - 1, v_si)
      on conflict (empresa_id, conta_bancaria_id, data) do update set saldo = excluded.saldo;
      insert into auditoria(empresa_id, tabela, registro_id, acao, antes, depois)
      values (c.empresa_id, 'saldos_bancarios', v_conta, 'UPDATE', jsonb_build_object('data', v_ini - 1, 'saldo', v_ant),
              jsonb_build_object('data', v_ini - 1, 'saldo', v_si, 'origem', 'extrato '||coalesce(p->>'arquivo','')));
    end if;
  end if;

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

-- ---------- Grupos de conciliação (uso interno: valida e grava um grupo) ----------
create or replace function public.conc__grupo(p_emp uuid, p_linhas uuid[], p_titulos uuid[], p_vinculo text, p_auto boolean)
returns uuid language plpgsql security definer set search_path to 'public' as $$
declare g uuid := gen_random_uuid(); n_l int; n_c int; v_soma numeric; v_tit numeric; v_contas int; v_conta uuid;
        v_pos int; v_neg int; v_dias int; r record;
begin
  if p_vinculo not in ('pagamento','transferencia','estorno','aplicacao') then raise exception 'Tipo de vínculo inválido.'; end if;
  p_linhas := coalesce(p_linhas, '{}'); p_titulos := coalesce(p_titulos, '{}');
  select count(*), count(distinct conta_bancaria_id), coalesce(sum(valor),0), min(conta_bancaria_id::text)::uuid,
         count(*) filter (where valor > 0), count(*) filter (where valor < 0), max(data) - min(data)
    into n_l, v_contas, v_soma, v_conta, v_pos, v_neg, v_dias
    from extrato_lancamentos where id = any(p_linhas) and empresa_id = p_emp;
  if n_l = 0 or n_l <> cardinality(p_linhas) then raise exception 'Linha do extrato não encontrada.'; end if;
  if exists (select 1 from extrato_lancamentos where id = any(p_linhas) and (status <> 'pendente' or grupo is not null)) then
    raise exception 'Linha do extrato já tratada.'; end if;
  perform 1 from extrato_lancamentos where id = any(p_linhas) for update;

  if p_vinculo = 'pagamento' then
    if v_pos > 0 then raise exception 'Despesa só se liga a saídas do extrato.'; end if;
    if v_contas > 1 then raise exception 'As saídas precisam ser da mesma conta.'; end if;
    if cardinality(p_titulos) = 0 then raise exception 'Escolha ao menos uma despesa.'; end if;
    select count(*), coalesce(sum(valor_pago),0) into n_c, v_tit from titulos_pagar
     where id = any(p_titulos) and empresa_id = p_emp and not controle_pagamentos and status = 'Pago' and conc_grupo is null
       and (conta_bancaria_id is null or conta_bancaria_id = v_conta);
    if n_c <> cardinality(p_titulos) then
      raise exception 'Despesa inválida para este vínculo (precisa ser antiga, paga, sem outro vínculo e sem outra conta).'; end if;
    if abs(v_tit + v_soma) > 0.005 then
      raise exception 'A soma das despesas (R$ %) não bate com as saídas do extrato (R$ %).',
        to_char(v_tit,'FM999G999G990D00'), to_char(-v_soma,'FM999G999G990D00'); end if;
    perform set_config('nexa.interno','1',true);
    update titulos_pagar set conc_grupo = g, conta_bancaria_id = v_conta where id = any(p_titulos);
    perform set_config('nexa.interno','0',true);
  else
    if cardinality(p_titulos) > 0 then raise exception 'Transferência, estorno e aplicação não levam despesas.'; end if;
    if p_vinculo = 'transferencia' and not (n_l = 2 and v_pos = 1 and v_neg = 1 and v_contas = 2 and abs(v_soma) < 0.005 and v_dias <= 3) then
      raise exception 'Transferência: escolha uma saída e uma entrada de mesmo valor, em contas diferentes, com até 3 dias de diferença.'; end if;
    if p_vinculo = 'estorno' and not (v_pos >= 1 and v_neg >= 1 and v_contas = 1 and abs(v_soma) < 0.005 and v_dias <= 5) then
      raise exception 'Estorno: escolha a saída e a devolução (mesma conta, soma zero).'; end if;
    if p_vinculo = 'aplicacao' and v_contas > 1 then raise exception 'Aplicação: uma conta por vez.'; end if;
  end if;

  update extrato_lancamentos set status = 'conciliado', grupo = g, vinculo = p_vinculo, conciliado_em = now(), conciliado_por = auth.uid(),
         observacao = case when p_auto then 'Conciliado automaticamente' else observacao end
   where id = any(p_linhas);
  return g;
end $$;
revoke execute on function public.conc__grupo(uuid, uuid[], uuid[], text, boolean) from public, anon, authenticated;

-- Grava vários grupos de uma vez (sugestões automáticas da tela ou vínculo manual).
-- Cada grupo é validado no banco; um grupo inválido é recusado com o motivo e não impede os demais.
create or replace function public.conc_vincular_grupos(p_empresa uuid, p_grupos jsonb, p_auto boolean default false)
returns jsonb language plpgsql security definer set search_path to 'public' as $$
declare gr jsonb; i int := 0; n int := 0; recus jsonb := '[]'; por jsonb := '{}';
begin
  if not pagar_pode_operar(p_empresa) then raise exception 'Sem permissão para conciliar.'; end if;
  if jsonb_typeof(p_grupos) <> 'array' then raise exception 'Nada para vincular.'; end if;
  for gr in select * from jsonb_array_elements(p_grupos) loop
    i := i + 1;
    begin
      perform conc__grupo(p_empresa,
        array(select jsonb_array_elements_text(coalesce(gr->'linhas','[]'))::uuid),
        array(select jsonb_array_elements_text(coalesce(gr->'titulos','[]'))::uuid),
        gr->>'vinculo', p_auto);
      n := n + 1;
      por := jsonb_set(por, array[gr->>'vinculo'], to_jsonb(coalesce((por->>(gr->>'vinculo'))::int,0) + 1));
    exception when others then
      recus := recus || jsonb_build_object('grupo', i, 'motivo', sqlerrm);
    end;
  end loop;
  if n > 0 then
    insert into logs(empresa_id, usuario_id, acao, detalhe)
    values (p_empresa, auth.uid(), 'Conciliação — vínculos', n||' grupo(s) '||case when p_auto then 'automáticos' else 'manuais' end||': '||por::text);
  end if;
  return jsonb_build_object('ok', true, 'criados', n, 'por_tipo', por, 'recusados', recus);
end $$;
revoke execute on function public.conc_vincular_grupos(uuid, jsonb, boolean) from public, anon;
grant execute on function public.conc_vincular_grupos(uuid, jsonb, boolean) to authenticated;

-- Desfaz um grupo: linhas voltam a pendente, despesas perdem o vínculo e a conta atribuída pela conciliação.
create or replace function public.conc_desfazer_grupo(p_grupo uuid) returns jsonb
language plpgsql security definer set search_path to 'public' as $$
declare v_emp uuid;
begin
  select empresa_id into v_emp from extrato_lancamentos where grupo = p_grupo limit 1;
  if v_emp is null then raise exception 'Vínculo não encontrado.'; end if;
  if not pagar_pode_operar(v_emp) then raise exception 'Sem permissão para conciliar.'; end if;
  perform set_config('nexa.interno','1',true);
  update titulos_pagar set conc_grupo = null, conta_bancaria_id = null where conc_grupo = p_grupo and not controle_pagamentos;
  perform set_config('nexa.interno','0',true);
  update extrato_lancamentos set status = 'pendente', grupo = null, vinculo = null, conciliado_em = null, conciliado_por = null, observacao = null
   where grupo = p_grupo;
  return jsonb_build_object('ok', true);
end $$;
revoke execute on function public.conc_desfazer_grupo(uuid) from public, anon;
grant execute on function public.conc_desfazer_grupo(uuid) to authenticated;

-- ---------- Dias de uma conta: saldo inicial, entradas, saídas, saldo final, saldo do extrato ----------
-- Abertura = saldo inicial do primeiro extrato importado da conta (com saldo). Cada dia começa
-- com o saldo final do dia anterior. "Saldo do extrato" = saldo que o banco informa ao fim do dia
-- (última linha do dia com saldo, ou saldo final/inicial de um arquivo importado nessa data).
create or replace function public.conc_dias(p_conta uuid, p_ini date, p_fim date)
returns table(data date, saldo_inicial numeric, entradas numeric, saidas numeric, saldo_final numeric,
              saldo_extrato numeric, diferenca numeric, fechado boolean, justificativa text, linhas int, pendentes int)
language plpgsql stable security definer set search_path to 'public' as $$
declare v_emp uuid; v_ab date; v_si numeric; v_ult date;
begin
  select empresa_id into v_emp from contas_bancarias where id = p_conta;
  if v_emp is null or not pagar_pode_operar(v_emp) then raise exception 'Sem permissão.'; end if;
  -- só até o último dia coberto por extrato (não fecha dia que o banco ainda não informou)
  select greatest((select max(i.periodo_fim) from importacoes i where i.conta_bancaria_id = p_conta),
                  (select max(e.data) from extrato_lancamentos e where e.conta_bancaria_id = p_conta)) into v_ult;
  select i.periodo_ini, i.saldo_inicial into v_ab, v_si from importacoes i
   where i.conta_bancaria_id = p_conta and i.saldo_inicial is not null and i.periodo_ini is not null
   order by i.periodo_ini, i.created_at limit 1;
  if v_ab is null then return; end if;
  return query
  with dias as (
    select d::date d from generate_series(v_ab, greatest(least(coalesce(p_fim, v_ult), v_ult), v_ab), interval '1 day') d
  ), mov as (
    select e.data, sum(e.valor) filter (where e.valor > 0) ent, -sum(e.valor) filter (where e.valor < 0) sai,
           count(*)::int n, count(*) filter (where e.status = 'pendente')::int pend
      from extrato_lancamentos e where e.conta_bancaria_id = p_conta group by e.data
  ), sld as (
    select distinct on (e.data) e.data, e.saldo from extrato_lancamentos e
     where e.conta_bancaria_id = p_conta and e.saldo is not null order by e.data, e.ordem desc nulls last, e.created_at desc
  ), simp as (
    select i.periodo_fim d, i.saldo_final s from importacoes i where i.conta_bancaria_id = p_conta and i.saldo_final is not null and i.periodo_fim is not null
    union all
    select i.periodo_ini - 1, i.saldo_inicial from importacoes i where i.conta_bancaria_id = p_conta and i.saldo_inicial is not null and i.periodo_ini is not null
  ), calc as (
    select x.d, coalesce(m.ent,0) ent, coalesce(m.sai,0) sai, coalesce(m.n,0) n, coalesce(m.pend,0) pend,
           v_si + sum(coalesce(m.ent,0) - coalesce(m.sai,0)) over (order by x.d) sf
      from dias x left join mov m on m.data = x.d
  )
  select c.d, round(c.sf - c.ent + c.sai, 2), round(c.ent,2), round(c.sai,2), round(c.sf,2),
         coalesce(s.saldo, (select max(z.s) from simp z where z.d = c.d)) se,
         round(c.sf - coalesce(s.saldo, (select max(z.s) from simp z where z.d = c.d)), 2),
         (f.id is not null), f.justificativa, c.n, c.pend
    from calc c left join sld s on s.data = c.d left join conc_fechamentos f on f.conta_bancaria_id = p_conta and f.data = c.d
   where c.d between coalesce(p_ini, v_ab) and coalesce(p_fim, c.d)
   order by c.d;
end $$;
revoke execute on function public.conc_dias(uuid, date, date) from public, anon;
grant execute on function public.conc_dias(uuid, date, date) to authenticated;

-- Fecha dias de uma conta. Dia com diferença entre o saldo calculado e o do extrato só fecha com justificativa.
-- Dias em sequência: não fecha um dia se houver dia anterior (desde a abertura) ainda aberto.
create or replace function public.conc_fechar_dias(p_conta uuid, p_ate date, p_justificativa text default null, p_so_sem_diferenca boolean default true)
returns jsonb language plpgsql security definer set search_path to 'public' as $$
declare v_emp uuid; d record; n int := 0; v_parou date; v_motivo text;
begin
  select empresa_id into v_emp from contas_bancarias where id = p_conta;
  if v_emp is null or not pagar_pode_operar(v_emp) then raise exception 'Sem permissão para fechar dias.'; end if;
  for d in select * from conc_dias(p_conta, null, p_ate) order by 1 loop
    if d.fechado then continue; end if;
    if d.diferenca is not null and abs(d.diferenca) > 0.005 then
      if p_so_sem_diferenca or coalesce(trim(p_justificativa),'') = '' then
        v_parou := d.data; v_motivo := 'diferença de R$ '||to_char(d.diferenca,'FM999G999G990D00')||' sem justificativa'; exit;
      end if;
    end if;
    insert into conc_fechamentos(empresa_id, conta_bancaria_id, data, saldo_inicial, entradas, saidas, saldo_final, saldo_extrato, diferenca, justificativa)
    values (v_emp, p_conta, d.data, d.saldo_inicial, d.entradas, d.saidas, d.saldo_final, d.saldo_extrato, d.diferenca,
            case when d.diferenca is not null and abs(d.diferenca) > 0.005 then trim(p_justificativa) end);
    n := n + 1;
  end loop;
  return jsonb_build_object('ok', true, 'fechados', n, 'parou_em', v_parou, 'motivo', v_motivo);
end $$;
revoke execute on function public.conc_fechar_dias(uuid, date, text, boolean) from public, anon;
grant execute on function public.conc_fechar_dias(uuid, date, text, boolean) to authenticated;

-- Reabre um dia (e os seguintes, que dependem do saldo dele). Motivo obrigatório; fica na auditoria.
create or replace function public.conc_reabrir_dia(p_conta uuid, p_data date, p_motivo text)
returns jsonb language plpgsql security definer set search_path to 'public' as $$
declare v_emp uuid; n int;
begin
  select empresa_id into v_emp from contas_bancarias where id = p_conta;
  if v_emp is null or not pagar_pode_operar(v_emp) then raise exception 'Sem permissão para reabrir dias.'; end if;
  if coalesce(trim(p_motivo),'') = '' then raise exception 'Informe o motivo da reabertura.'; end if;
  insert into auditoria(empresa_id, tabela, registro_id, acao, antes, depois)
  select v_emp, 'conc_fechamentos', p_conta, 'REABERTURA', jsonb_agg(to_jsonb(f) order by f.data), jsonb_build_object('motivo', trim(p_motivo), 'a_partir_de', p_data)
    from conc_fechamentos f where f.conta_bancaria_id = p_conta and f.data >= p_data having count(*) > 0;
  delete from conc_fechamentos where conta_bancaria_id = p_conta and data >= p_data;
  get diagnostics n = row_count;
  return jsonb_build_object('ok', true, 'reabertos', n);
end $$;
revoke execute on function public.conc_reabrir_dia(uuid, date, text) from public, anon;
grant execute on function public.conc_reabrir_dia(uuid, date, text) to authenticated;
