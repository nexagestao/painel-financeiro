-- Placa do terceiro no Contas a Pagar (sinistros com terceiro: acordo, reparo do veículo do terceiro).
-- Campo opcional, só informativo: não entra em obrigatoriedade, rateio nem base de placas.
alter table titulos_pagar add column if not exists placa_terceiro text;

-- pagar_salvar: grava placa_terceiro em todas as parcelas criadas/alteradas na chamada,
-- só quando a chave vem no payload (chamadas antigas não mexem no campo).
do $mig$
declare d text;
begin
  d := pg_get_functiondef('pagar_salvar(jsonb)'::regprocedure);
  if position('placa_terceiro' in d) = 0 then
    d := replace(d, $a$  if p ? 'data_prevista' then$a$,
$b$  if p ? 'placa_terceiro' then
    perform set_config('nexa.interno','1',true);
    update titulos_pagar set placa_terceiro = nullif(upper(regexp_replace(coalesce(p->>'placa_terceiro',''),'[^A-Za-z0-9]','','g')),'')
     where id = any(v_ids);
  end if;
  if p ? 'data_prevista' then$b$);
    execute d;
  end if;
end $mig$;
