-- Rateio não trava mais a despesa (pedido da Gabi, 28/12/2026): despesas como Itraker e Sabemi mudam de
-- valor todo mês e o rateio (por placa, por cooperativa ou por categoria) deixava de fechar, impedindo salvar.
-- Agora a despesa é gravada e o problema fica em titulos_pagar.rateio_pendente (texto; null = rateio ok).
-- Enquanto pendente, os pesos do rateio são proporcionais aos valores informados (somam 100%).
-- Continuam bloqueando só erros de digitação: categoria inválida/repetida, placa ou cooperativa repetida,
-- menos de duas linhas.
alter table titulos_pagar add column if not exists rateio_pendente text;

do $mig$
declare d text := pg_get_functiondef('public.pagar_salvar(jsonb)'::regprocedure); o text;
  procedure_rep text[][] := array[
   [$a$v_rc jsonb; v_rc_soma numeric; v_rc_tem boolean := p ? 'rateio_categorias';$a$,
    $b$v_rc jsonb; v_rc_soma numeric; v_rc_tem boolean := p ? 'rateio_categorias';
  v_pend text[] := '{}';$b$],
   [$a$raise exception 'Rateio por categoria: o valor de cada categoria precisa ser maior que zero.'; end if;$a$,
    $b$v_pend := v_pend || 'Rateio por categoria: falta o valor de alguma categoria'::text; end if;$b$],
   [$a$raise exception 'Rateio por categoria: as categorias somam R$ % e a despesa é R$ % (precisa fechar).',$a$,
    $b$v_pend := v_pend || format('Rateio por categoria: as categorias somam R$ %s e a despesa é R$ %s',$b$],
   [$a$raise exception 'Rateio por placa: as placas somam R$ % e a despesa é R$ % (precisa fechar).',$a$,
    $b$v_pend := v_pend || format('Rateio por placa: as placas somam R$ %s e a despesa é R$ %s',$b$],
   [$a$round((e->>'valor')::numeric / v_valor * 100, 4)) order by o)
               from jsonb_array_elements(v_rc)$a$,
    $b$round(coalesce((e->>'valor')::numeric,0) / coalesce(nullif(v_rc_soma,0), v_valor) * 100, 4)) order by o)
               from jsonb_array_elements(v_rc)$b$],
   [$a$then raise exception 'Rateio por placa: informe a placa de cada linha.'; end if;$a$,
    $b$then v_pend := v_pend || 'Rateio por placa: falta a placa de alguma linha'::text; end if;$b$],
   [$a$(select count(distinct e->>'placa') from jsonb_array_elements(v_rat) e) <> jsonb_array_length(v_rat)$a$,
    $b$(select count(distinct e->>'placa') from jsonb_array_elements(v_rat) e) <> (select count(e->>'placa') from jsonb_array_elements(v_rat) e)$b$],
   [$a$then raise exception 'Rateio por placa: informe a cooperativa de cada placa.'; end if;$a$,
    $b$then v_pend := v_pend || 'Rateio por placa: falta a cooperativa de alguma placa'::text; end if;$b$],
   [$a$then raise exception 'Rateio por placa: o valor de cada placa precisa ser maior que zero.'; end if;$a$,
    $b$then v_pend := v_pend || 'Rateio por placa: falta o valor de alguma placa'::text; end if;$b$],
   [$a$round((e->>'valor')::numeric / v_valor * 100, 4)) order by o)
                from jsonb_array_elements(v_rat)$a$,
    $b$round(coalesce((e->>'valor')::numeric,0) / coalesce(nullif(v_valor_rat,0), v_valor) * 100, 4)) order by o)
                from jsonb_array_elements(v_rat)$b$],
   [$a$then raise exception 'Rateio: escolha a cooperativa de cada linha.'; end if;$a$,
    $b$then v_pend := v_pend || 'Rateio: falta a cooperativa de alguma linha'::text; end if;$b$],
   [$a$then raise exception 'Rateio: todo percentual precisa ser maior que zero.'; end if;$a$,
    $b$then v_pend := v_pend || 'Rateio: falta o percentual de alguma cooperativa'::text; end if;$b$],
   [$a$then raise exception 'Rateio: os percentuais somam % %% (precisa fechar 100 %%).', v_valor_rat; end if;$a$,
    $b$then v_pend := v_pend || format('Rateio: os percentuais somam %s%%', v_valor_rat); end if;$b$],
   [$a$raise exception 'Cooperativa fora do cadastro. Cadastre-a em "Cooperativas e voluntários".';$a$,
    $b$if v_rat is null then raise exception 'Cooperativa fora do cadastro. Cadastre-a em "Cooperativas e voluntários".'; end if;
      v_pend := v_pend || 'Rateio: cooperativa fora do cadastro (cadastre em Cooperativas e voluntários)'::text;$b$],
   [$a$rateio, cooperativa_rateio, rateio_categorias)$a$,
    $b$rateio, cooperativa_rateio, rateio_categorias, rateio_pendente)$b$],
   [$a$v_vol, v_assoc, v_rat, v_rat_nomes, v_rc)$a$,
    $b$v_vol, v_assoc, v_rat, v_rat_nomes, v_rc, nullif(array_to_string(v_pend,'; '),''))$b$],
   [$a$rateio = v_rat, cooperativa_rateio = v_rat_nomes,$a$,
    $b$rateio = v_rat, cooperativa_rateio = v_rat_nomes, rateio_pendente = nullif(array_to_string(v_pend,'; '),''),$b$],
   [$a$return jsonb_build_object('ok', true, 'ids', to_jsonb(v_ids), 'serie_id', v_serie);$a$,
    $b$return jsonb_build_object('ok', true, 'ids', to_jsonb(v_ids), 'serie_id', v_serie, 'rateio_pendente', nullif(array_to_string(v_pend,'; '),''));$b$]
  ];
  i int;
begin
  for i in 1..array_length(procedure_rep,1) loop
    o := d; d := replace(d, procedure_rep[i][1], procedure_rep[i][2]);
    if d = o then raise exception 'pagar_salvar: trecho % não encontrado', i; end if;
  end loop;
  -- fecha o format() das duas mensagens de soma (categoria e placa)
  o := d;
  d := replace(d, $a$replace(to_char(v_valor,'FM999999990.00'),'.',','); end if;$a$, $b$replace(to_char(v_valor,'FM999999990.00'),'.',',')); end if;$b$);
  if d = o then raise exception 'pagar_salvar: fechamento do format não encontrado'; end if;
  execute d;
end $mig$;
