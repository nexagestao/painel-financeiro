-- ===== Fase 1: repetição — alcance "toda a série" na edição =====
-- pagar_salvar aceita escopo 'serie': além desta parcela, altera TODAS as outras
-- parcelas da série (anteriores e próximas) que estão em aberto e sem pagamento.
-- Parcelas pagas, parcialmente pagas ou canceladas nunca são alteradas em lote.
-- (Patch pontual na definição atual da função, sem reescrever o restante.)
do $$
declare d text;
begin
  d := pg_get_functiondef('public.pagar_salvar(jsonb)'::regprocedure);
  if position('v_escopo in (''seguintes'',''serie'')' in d) = 0 then
    d := replace(d, '(v_escopo = ''seguintes'' and v_old.serie_id is not null', '(v_escopo in (''seguintes'',''serie'') and v_old.serie_id is not null');
    d := replace(d, 'and t.parcela_num > v_old.parcela_num and t.status = ''Em aberto''',
                    'and t.id <> v_id and (v_escopo = ''serie'' or t.parcela_num > v_old.parcela_num) and t.status = ''Em aberto''');
    d := replace(d, 'Cadastre-a em \"Cooperativas e voluntários\".', 'Cadastre-a em "Cooperativas, voluntários e placas".');
    if position('v_escopo in (''seguintes'',''serie'')' in d) = 0 then raise exception 'pagar_salvar: trecho esperado não encontrado'; end if;
    execute d;
  end if;
end $$;
