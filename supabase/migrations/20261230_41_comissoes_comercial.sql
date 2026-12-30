-- Comissões do comercial (Agibens): recorrência + ajuda profissional (Paraná) + captação por placa, por consultor (voluntário).
-- Reaproveita o módulo Recorrência: rec_negociacoes (contrato de cada consultor) e rec_apuracoes (valor de cada mês).
-- competencia = mês do PAGAMENTO (igual à Dunorte): 2026-11 paga o resultado de 2026-10.
-- Paraná (cooperativas "PR - ...") recebe no dia 20; os demais no dia 15. Ajuda profissional só no Paraná.

alter table public.rec_negociacoes add column if not exists voluntario text;
alter table public.rec_apuracoes add column if not exists ajuda numeric,
  add column if not exists captacao numeric, add column if not exists captacao_placas int,
  add column if not exists data_pagamento date;

-- Veículos com o produto adicional AJUDA PROFISSIONAL de cada mês (planilha da Débora), com o "pagou?" já calculado.
create table if not exists public.rec_ajuda_itens (
  id uuid primary key default gen_random_uuid(),
  empresa_id uuid not null references public.empresas(id),
  competencia text not null check (competencia ~ '^\d{4}-\d{2}$'),
  cooperativa text, voluntario text, associado text, placa text,
  valor numeric not null default 0, pago boolean not null default false,
  arquivo text, importado_em timestamptz not null default now(), importado_por uuid default auth.uid()
);
create index if not exists rec_ajuda_itens_comp on public.rec_ajuda_itens(empresa_id, competencia);
alter table public.rec_ajuda_itens enable row level security;
revoke all on public.rec_ajuda_itens from anon;
grant select, insert, update, delete on public.rec_ajuda_itens to authenticated;
drop policy if exists rec_ajuda_select on public.rec_ajuda_itens;
create policy rec_ajuda_select on public.rec_ajuda_itens for select to authenticated using (rec_papel(empresa_id) is not null);
drop policy if exists rec_ajuda_write on public.rec_ajuda_itens;
create policy rec_ajuda_write on public.rec_ajuda_itens for all to authenticated
  using (rec_papel(empresa_id) = any (array['admin','apurador'])) with check (rec_papel(empresa_id) = any (array['admin','apurador']));

-- Troca os itens de ajuda profissional de uma competência (tudo ou nada).
create or replace function public.rec_ajuda_importar(p_empresa uuid, p_comp text, p_arquivo text, p_itens jsonb)
returns jsonb language plpgsql security definer set search_path to 'public' as $f$
declare n int;
begin
  if coalesce(rec_papel(p_empresa),'') not in ('admin','apurador') then raise exception 'Sem permissão para importar.'; end if;
  if p_comp !~ '^\d{4}-\d{2}$' then raise exception 'Competência inválida.'; end if;
  if (select conferencia from rec_apuracoes where empresa_id = p_empresa and competencia = p_comp and conferencia = 'liberado' limit 1) is not null then
    raise exception 'Este mês já foi liberado para o comercial. Desfaça a liberação antes de importar de novo.'; end if;
  delete from rec_ajuda_itens where empresa_id = p_empresa and competencia = p_comp;
  insert into rec_ajuda_itens(empresa_id, competencia, cooperativa, voluntario, associado, placa, valor, pago, arquivo)
  select p_empresa, p_comp, nullif(trim(e->>'cooperativa'),''), nullif(trim(e->>'voluntario'),''), nullif(trim(e->>'associado'),''),
         nullif(upper(trim(e->>'placa')),''), round(coalesce((e->>'valor')::numeric,0),2), coalesce((e->>'pago')::boolean,false), p_arquivo
    from jsonb_array_elements(p_itens) e;
  get diagnostics n = row_count;
  insert into logs(empresa_id, usuario_id, acao, detalhe) values (p_empresa, auth.uid(), 'Comissões — ajuda profissional importada', p_comp||': '||n||' veículo(s) de '||coalesce(p_arquivo,''));
  return jsonb_build_object('ok', true, 'itens', n);
end $f$;
revoke all on function public.rec_ajuda_importar(uuid,text,text,jsonb) from public, anon;
grant execute on function public.rec_ajuda_importar(uuid,text,text,jsonb) to authenticated;

-- Base da recorrência: mensalidades (1.1.01) recebidas no mês de referência, por cooperativa e voluntário.
create or replace function public.rec_comercial_base(p_empresa uuid, p_mes text)
returns table(cooperativa text, voluntario text, boletos int, total numeric)
language sql stable security definer set search_path to 'public' as $f$
  select coalesce(nullif(trim(t.cooperativa),''),'(sem cooperativa)'), nullif(trim(t.voluntario),''), count(*)::int, round(sum(coalesce(t.valor_recebido,0)),2)
    from titulos_receber t
   where rec_papel(p_empresa) is not null and t.empresa_id = p_empresa and t.status = 'Recebido' and t.conta_codigo = '1.1.01'
     and to_char(t.recebimento,'YYYY-MM') = p_mes
   group by 1, 2;
$f$;
-- Boletos que formaram a base de um consultor (para ele conferir).
create or replace function public.rec_comercial_boletos(p_empresa uuid, p_mes text, p_voluntario text)
returns table(recebimento date, associado text, placa text, cooperativa text, valor numeric)
language sql stable security definer set search_path to 'public' as $f$
  select t.recebimento, coalesce(t.associado, t.cliente), t.placa, t.cooperativa, t.valor_recebido
    from titulos_receber t
   where rec_papel(p_empresa) is not null and t.empresa_id = p_empresa and t.status = 'Recebido' and t.conta_codigo = '1.1.01'
     and to_char(t.recebimento,'YYYY-MM') = p_mes and coalesce(nullif(trim(t.voluntario),''),'') = coalesce(p_voluntario,'')
   order by t.recebimento, 2;
$f$;
revoke all on function public.rec_comercial_base(uuid,text) from public, anon;
revoke all on function public.rec_comercial_boletos(uuid,text,text) from public, anon;
grant execute on function public.rec_comercial_base(uuid,text) to authenticated;
grant execute on function public.rec_comercial_boletos(uuid,text,text) to authenticated;
