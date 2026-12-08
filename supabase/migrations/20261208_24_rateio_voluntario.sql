-- Rateio por cooperativa e voluntário (aplicado em produção em 08/12/2026)
-- titulos_receber ganha placa/associado/voluntario/nosso_numero (preenchidos pelo relatório de boletos do SGA)
alter table public.titulos_receber add column if not exists placa text, add column if not exists associado text,
  add column if not exists voluntario text, add column if not exists nosso_numero text;

-- Partes do rateio de cada despesa (percentual por cooperativa + voluntário), lidas pelo "Resultado por Cooperativa/Voluntário"
create or replace view public.titulo_rateio_partes with (security_invoker=true) as
select t.empresa_id, t.id titulo_id, coalesce(e->>'cooperativa','') cooperativa, coalesce(e->>'voluntario','') voluntario,
  round(sum(coalesce((e->>'valor')::numeric/nullif(t.valor_previsto,0), (e->>'pct')::numeric/100)),8) peso
from titulos_pagar t, jsonb_array_elements(t.rateio) e
where t.cancelado_em is null and jsonb_typeof(t.rateio)='array' and t.valor_previsto<>0 and (e ? 'valor' or e ? 'pct')
group by t.empresa_id, t.id, t.valor_previsto, coalesce(e->>'cooperativa',''), coalesce(e->>'voluntario','');
revoke all on public.titulo_rateio_partes from anon;
grant select on public.titulo_rateio_partes to authenticated;

-- hub__ratear(titulo): rateia lançamentos da Hub sem placa pela base de adm de conta
-- (boletos recebidos no mês por cooperativa + voluntário). Ver função em produção.
