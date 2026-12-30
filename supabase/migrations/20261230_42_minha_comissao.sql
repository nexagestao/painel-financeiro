-- "Minha comissão": acesso do comercial (consultor e regional) só aos próprios valores LIBERADOS.
-- Papel 'comercial' em rec_equipe, ligado a um voluntário (consultor) e/ou a cooperativas (regional).
-- O comercial não lê as tabelas da recorrência: só recebe o que é dele pelas funções abaixo.
alter table public.rec_equipe add column if not exists voluntario text,
  add column if not exists cooperativas text[] not null default '{}';
alter table public.rec_equipe drop constraint if exists rec_equipe_papel_check;
alter table public.rec_equipe add constraint rec_equipe_papel_check check (papel = any (array['apurador','conferente','leitor','comercial']));

-- Políticas de leitura: equipe interna (admin, apurador, conferente, leitor); o comercial fica de fora.
drop policy if exists rec_neg_select on public.rec_negociacoes;
create policy rec_neg_select on public.rec_negociacoes for select using (coalesce(rec_papel(empresa_id),'comercial') <> 'comercial');
drop policy if exists rec_apu_select on public.rec_apuracoes;
create policy rec_apu_select on public.rec_apuracoes for select using (coalesce(rec_papel(empresa_id),'comercial') <> 'comercial');
drop policy if exists rec_vendas_select on public.rec_vendas;
create policy rec_vendas_select on public.rec_vendas for select using (coalesce(rec_papel(empresa_id),'comercial') <> 'comercial');
drop policy if exists rec_ajuda_select on public.rec_ajuda_itens;
create policy rec_ajuda_select on public.rec_ajuda_itens for select to authenticated using (coalesce(rec_papel(empresa_id),'comercial') <> 'comercial');

create or replace function public.rec_comercial_base(p_empresa uuid, p_mes text)
returns table(cooperativa text, voluntario text, boletos int, total numeric)
language sql stable security definer set search_path to 'public' as $f$
  select coalesce(nullif(trim(t.cooperativa),''),'(sem cooperativa)'), nullif(trim(t.voluntario),''), count(*)::int, round(sum(coalesce(t.valor_recebido,0)),2)
    from titulos_receber t
   where coalesce(rec_papel(p_empresa),'comercial') <> 'comercial' and t.empresa_id = p_empresa and t.status = 'Recebido' and t.conta_codigo = '1.1.01'
     and to_char(t.recebimento,'YYYY-MM') = p_mes
   group by 1, 2;
$f$;
create or replace function public.rec_comercial_boletos(p_empresa uuid, p_mes text, p_voluntario text)
returns table(recebimento date, associado text, placa text, cooperativa text, valor numeric)
language sql stable security definer set search_path to 'public' as $f$
  select t.recebimento, coalesce(t.associado, t.cliente), t.placa, t.cooperativa, t.valor_recebido
    from titulos_receber t
   where coalesce(rec_papel(p_empresa),'comercial') <> 'comercial' and t.empresa_id = p_empresa and t.status = 'Recebido' and t.conta_codigo = '1.1.01'
     and to_char(t.recebimento,'YYYY-MM') = p_mes and coalesce(nullif(trim(t.voluntario),''),'') = coalesce(p_voluntario,'')
   order by t.recebimento, 2;
$f$;

-- O comercial NÃO é vinculado à empresa (usuario_empresas): esse vínculo abre a leitura dos dados financeiros.
-- O acesso dele vem só de rec_equipe (papel 'comercial', ativo, usuário ativo) e só por estas funções.
create or replace function public.rec_papel_ext(p_empresa uuid)
returns text language sql stable security definer set search_path to 'public' as $f$
  select coalesce(public.rec_papel(p_empresa),
    (select 'comercial' from public.rec_equipe r join public.usuarios u on u.id = r.usuario_id
      where r.usuario_id = auth.uid() and r.empresa_id = p_empresa and r.ativo and r.papel = 'comercial' and u.ativo limit 1));
$f$;
revoke all on function public.rec_papel_ext(uuid) from public, anon;
grant execute on function public.rec_papel_ext(uuid) to authenticated;
-- Empresas em que o usuário tem acesso de comercial (para o login que só vê "Minha comissão").
create or replace function public.rec_minhas_empresas()
returns jsonb language sql stable security definer set search_path to 'public' as $f$
  select coalesce(jsonb_agg(jsonb_build_object('id', e.id, 'nome', e.nome, 'voluntario', r.voluntario, 'cooperativas', r.cooperativas)), '[]'::jsonb)
    from public.rec_equipe r join public.usuarios u on u.id = r.usuario_id join public.empresas e on e.id = r.empresa_id
   where r.usuario_id = auth.uid() and r.ativo and r.papel = 'comercial' and u.ativo and e.ativa;
$f$;
revoke all on function public.rec_minhas_empresas() from public, anon;
grant execute on function public.rec_minhas_empresas() to authenticated;

-- Comissões liberadas que o usuário pode ver: a equipe interna vê todas; o comercial vê a dele e a das cooperativas dele.
create or replace function public.rec_minha_comissao(p_empresa uuid)
returns jsonb language plpgsql stable security definer set search_path to 'public' as $f$
declare v_papel text := rec_papel_ext(p_empresa); v_vol text; v_coops text[];
begin
  if v_papel is null then return '[]'::jsonb; end if;
  if v_papel = 'comercial' then
    select upper(trim(voluntario)), coalesce(cooperativas,'{}') into v_vol, v_coops from rec_equipe
     where usuario_id = auth.uid() and empresa_id = p_empresa and ativo limit 1;
  end if;
  return coalesce((select jsonb_agg(jsonb_build_object(
      'competencia', a.competencia, 'mes_ref', a.calculo->>'mes_ref', 'voluntario', n.voluntario, 'cooperativa', a.calculo->>'cooperativa',
      'boletos', (a.calculo->>'boletos')::int, 'pct', (a.calculo->>'pct')::numeric, 'por_placa', (a.calculo->>'por_placa')::numeric,
      'ajuda_veiculos', (a.calculo->>'ajuda_veiculos')::int, 'base', a.valor_base, 'recorrencia', a.valor_recorrencia,
      'ajuda', a.ajuda, 'captacao', a.captacao, 'placas', a.captacao_placas, 'total', a.valor_receber, 'data_pagamento', a.data_pagamento)
      order by a.competencia desc, n.voluntario)
    from rec_apuracoes a join rec_negociacoes n on n.id = a.negociacao_id
   where a.empresa_id = p_empresa and a.conferencia = 'liberado' and n.voluntario is not null
     and (v_papel <> 'comercial' or upper(trim(n.voluntario)) = v_vol or (a.calculo->>'cooperativa') = any (v_coops))), '[]'::jsonb);
end $f$;

-- Detalhe de uma comissão liberada: veículos da ajuda profissional e boletos que formaram a base.
create or replace function public.rec_minha_detalhe(p_empresa uuid, p_comp text, p_voluntario text)
returns jsonb language plpgsql stable security definer set search_path to 'public' as $f$
declare v_papel text := rec_papel_ext(p_empresa); v_vol text; v_coops text[]; a record;
begin
  if v_papel is null then raise exception 'Sem acesso.'; end if;
  select x.*, n.voluntario into a from rec_apuracoes x join rec_negociacoes n on n.id = x.negociacao_id
   where x.empresa_id = p_empresa and x.competencia = p_comp and n.voluntario = p_voluntario and x.conferencia = 'liberado' limit 1;
  if a.id is null then raise exception 'Comissão não encontrada ou ainda não liberada.'; end if;
  if v_papel = 'comercial' then
    select upper(trim(voluntario)), coalesce(cooperativas,'{}') into v_vol, v_coops from rec_equipe where usuario_id = auth.uid() and empresa_id = p_empresa and ativo limit 1;
    if not (upper(trim(p_voluntario)) = v_vol or (a.calculo->>'cooperativa') = any (v_coops)) then raise exception 'Sem acesso a esta comissão.'; end if;
  end if;
  return jsonb_build_object(
    'ajuda', coalesce((select jsonb_agg(jsonb_build_object('placa', i.placa, 'associado', i.associado, 'valor', i.valor, 'pago', i.pago) order by i.pago desc, i.placa)
                from rec_ajuda_itens i where i.empresa_id = p_empresa and i.competencia = p_comp and i.voluntario = p_voluntario and i.cooperativa ~* '^\s*PR\s*-'), '[]'::jsonb),
    'boletos', coalesce((select jsonb_agg(jsonb_build_object('recebimento', t.recebimento, 'associado', coalesce(t.associado, t.cliente), 'placa', t.placa, 'valor', t.valor_recebido) order by t.recebimento)
                from titulos_receber t where t.empresa_id = p_empresa and t.status = 'Recebido' and t.conta_codigo = '1.1.01'
                 and to_char(t.recebimento,'YYYY-MM') = a.calculo->>'mes_ref' and coalesce(nullif(trim(t.voluntario),''),'') = p_voluntario), '[]'::jsonb));
end $f$;
revoke all on function public.rec_minha_comissao(uuid) from public, anon;
revoke all on function public.rec_minha_detalhe(uuid,text,text) from public, anon;
grant execute on function public.rec_minha_comissao(uuid) to authenticated;
grant execute on function public.rec_minha_detalhe(uuid,text,text) to authenticated;
