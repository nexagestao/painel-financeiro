-- Fase 3 — ajuste: no lote, os campos obrigatórios da categoria (placa, cooperativa, voluntário,
-- associado) só são cobrados quando o lote muda categoria, placa ou cooperativa. Assim, trocar
-- só a observação ou o departamento não fica travado por despesa com cadastro incompleto.
-- pagar_salvar ganha a exceção pelo ajuste interno nexa.lote_sem_obrig, que só pagar_lote__um liga.
do $mig$
declare d text := pg_get_functiondef('public.pagar_salvar(jsonb)'::regprocedure);
  a text := 'if p ? ''voluntario'' and array_length(v_falta,1) > 0 then';
  b text := 'if p ? ''voluntario'' and array_length(v_falta,1) > 0 and coalesce(current_setting(''nexa.lote_sem_obrig'', true),'''') <> ''1'' then';
begin
  if position(a in d) = 0 then raise exception 'trecho de pagar_salvar não encontrado'; end if;
  execute replace(d, a, b);
end $mig$;
-- pagar_lote__um: ver o corpo aplicado (migração "pagar_lote_obrigatorios"); a diferença para a 19 é
-- ligar nexa.lote_sem_obrig antes de pagar_salvar quando o lote não muda conta_codigo, placa nem cooperativa.
