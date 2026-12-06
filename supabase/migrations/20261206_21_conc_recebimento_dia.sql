-- Conciliação simplificada: novo tipo de vínculo "recebimento" — as entradas de UM dia, de UMA conta,
-- conferidas pela soma (boletos liquidados, PIX recebidos). Não cria título nem mexe no Contas a
-- Receber: só marca as linhas do extrato como conciliadas, num grupo que pode ser desfeito
-- (conc_desfazer_grupo). Regras: só entradas, mesma conta, mesmo dia, linha ainda pendente.
do $mig$
declare d text := pg_get_functiondef('public.conc__grupo(uuid,uuid[],uuid[],text,boolean)'::regprocedure);
  a1 text := 'if p_vinculo not in (''pagamento'',''transferencia'',''estorno'',''aplicacao'') then';
  b1 text := 'if p_vinculo not in (''pagamento'',''transferencia'',''estorno'',''aplicacao'',''recebimento'') then';
  a2 text := 'if p_vinculo = ''aplicacao'' and v_contas > 1 then raise exception ''Aplicação: uma conta por vez.''; end if;';
  b2 text := a2 || E'\n    if p_vinculo = ''recebimento'' and not (v_neg = 0 and v_pos = n_l and v_contas = 1 and v_dias = 0) then\n      raise exception ''Recebimento do dia: só entradas, da mesma conta e do mesmo dia.''; end if;';
  a3 text := 'raise exception ''Transferência, estorno e aplicação não levam despesas.''';
  b3 text := 'raise exception ''Transferência, estorno, aplicação e recebimento do dia não levam despesas.''';
begin
  if position(a1 in d) = 0 or position(a2 in d) = 0 or position(a3 in d) = 0 then raise exception 'trecho de conc__grupo não encontrado'; end if;
  execute replace(replace(replace(d, a1, b1), a2, b2), a3, b3);
end $mig$;

alter table public.extrato_lancamentos drop constraint extrato_lancamentos_vinculo_chk;
alter table public.extrato_lancamentos add constraint extrato_lancamentos_vinculo_chk
  check (vinculo is null or vinculo = any (array['pagamento','transferencia','estorno','aplicacao','recebimento']));
