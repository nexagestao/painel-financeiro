-- Reserva de sinistro: pedido programado aprovado vira despesa em 4.2.01 (Sinistros a Pagar provisionados),
-- fora da DRE. Na baixa, a categoria de sinistro (2.1, exceto as redutoras 2.1.06 e 2.1.99) é obrigatória
-- e passa a ser a categoria da despesa: só então ela entra na DRE.
-- Vale para toda baixa (individual, em lote e pela conciliação), porque todas passam por pagar_registrar_pagamento.
do $mig$
declare d text := pg_get_functiondef('public.pagar_registrar_pagamento(jsonb)'::regprocedure);
  a text := $a$  select coalesce(sum(valor_principal),0) into v_pago from pagar_pagamentos where titulo_id = v_tit and not estornado;$a$;
  b text := $b$  if t.conta_codigo = '4.2.01' then
    v_cat := nullif(trim(p->>'conta_codigo'),'');
    if v_cat is null then raise exception 'Reserva de sinistro: escolha a categoria de sinistro (2.1) do pagamento.'; end if;
    if v_cat not like '2.1.%' or v_cat in ('2.1.06','2.1.99')
       or not exists (select 1 from plano_contas where empresa_id = t.empresa_id and codigo = v_cat and tipo = 'A' and ativa) then
      raise exception 'Reserva de sinistro: categoria % inválida (use uma conta de sinistro 2.1).', v_cat; end if;
    v_int := coalesce(current_setting('nexa.interno', true), '0');
    perform set_config('nexa.interno','1',true);
    update titulos_pagar set conta_codigo = v_cat, updated_at = now(), updated_by = auth.uid() where id = v_tit;
    perform set_config('nexa.interno', v_int, true);
    insert into logs(empresa_id, usuario_id, acao, detalhe)
    values (t.empresa_id, auth.uid(), 'Contas a Pagar — reserva de sinistro paga',
            t.fornecedor||coalesce(' — '||t.placa,'')||': 4.2.01 → '||v_cat);
  end if;
$b$;
begin
  if position(a in d) = 0 then raise exception 'trecho de pagar_registrar_pagamento não encontrado'; end if;
  d := replace(d, a, b || a);
  d := replace(d, $x$v_conta uuid := nullif(p->>'conta_bancaria_id','')::uuid;$x$, $x$v_conta uuid := nullif(p->>'conta_bancaria_id','')::uuid; v_cat text; v_int text;$x$);
  execute d;
end $mig$;
