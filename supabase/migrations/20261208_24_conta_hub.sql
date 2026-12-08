-- Fase 6 — Conta da HUB (adiantamentos).
-- Envio de dinheiro para a HUB (inclusive caução) = despesa do Contas a Pagar na conta patrimonial
-- 4.1.02 "Adiantamentos à HUB": sai do banco, casa com o extrato na conciliação e fica FORA da DRE
-- (grupo 4 não entra no resultado nem no fluxo).
-- Gasto feito pela HUB = despesa normal (categoria, placa, cooperativa) paga pela conta "HUB"
-- (contas_bancarias.tipo = 'adiantamento'): entra na DRE e no Resultado por Cooperativa.
-- Saldo da HUB = envios pagos − gastos pagos pela conta HUB (+ saldo_inicial, zero).
-- Vale a partir de 01/12/2026 (decisão da gestora); o que foi lançado antes fica como está.
alter table public.contas_bancarias add column if not exists tipo text not null default 'banco';
do $$ begin
  if not exists (select 1 from pg_constraint where conname = 'contas_bancarias_tipo_chk') then
    alter table public.contas_bancarias add constraint contas_bancarias_tipo_chk check (tipo in ('banco','adiantamento'));
  end if;
end $$;
comment on column public.contas_bancarias.tipo is 'banco: conta com extrato; adiantamento: dinheiro adiantado a terceiro (ex.: HUB), sem extrato, fora do saldo bancário e da conciliação.';

insert into public.plano_contas(empresa_id, codigo, nome, tipo, classificacao, pai_codigo, redutora, natureza, ativa, observacao)
select 'afa74427-da67-4f1b-9789-bd8d7937284e', '4.1.02', 'Adiantamentos à HUB', 'A', 'Patrimonial', '4.1', false, 'saida', true,
       'Envios e caução para a HUB. Fora da DRE: o custo entra quando a HUB paga cada despesa (conta HUB).'
where not exists (select 1 from public.plano_contas where empresa_id = 'afa74427-da67-4f1b-9789-bd8d7937284e' and codigo = '4.1.02');

insert into public.contas_bancarias(empresa_id, banco, nome, saldo_inicial, ativa, considerar_fluxo, tipo)
select 'afa74427-da67-4f1b-9789-bd8d7937284e', 'HUB', 'Adiantamentos (envios e caução)', 0, true, false, 'adiantamento'
where not exists (select 1 from public.contas_bancarias where empresa_id = 'afa74427-da67-4f1b-9789-bd8d7937284e' and tipo = 'adiantamento');

-- trava: envio para a HUB (grupo 4) não pode ser pago pela própria conta HUB
do $mig$
declare d text := pg_get_functiondef('public.pagar_registrar_pagamento(jsonb)'::regprocedure);
  a text := $a$    raise exception 'Conta bancária inválida.'; end if;$a$;
  b text := $b$    raise exception 'Conta bancária inválida.'; end if;
  if v_conta is not null and t.conta_codigo like '4.%'
     and exists (select 1 from contas_bancarias where id = v_conta and tipo = 'adiantamento') then
    raise exception 'Envio para a HUB sai de uma conta bancária (Itaú, Hinova, Asaas), não da própria conta HUB.'; end if;$b$;
begin
  if position(a in d) = 0 then raise exception 'trecho de pagar_registrar_pagamento não encontrado'; end if;
  execute replace(d, a, b);
end $mig$;
