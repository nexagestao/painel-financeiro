-- Rateio POR PLACA no Contas a Pagar: uma NF que cobre várias placas (ex.: guincho de 4 placas).
-- Usa a MESMA coluna titulos_pagar.rateio do rateio por cooperativa; cada linha passa a ser
--   {placa, cooperativa, associado, voluntario, valor, pct}  (pct = valor / valor da despesa × 100).
-- Regras (no banco): pelo menos duas placas, placa sem repetir, cooperativa em toda linha (pode repetir
-- entre placas), valor > 0 e a soma das placas = valor da despesa (em centavos).
-- cooperativa_rateio guarda as cooperativas distintas; com uma só, ela também vai em cooperativa.
-- placa/associado/voluntário da despesa ficam vazios: os dados de cada placa estão no rateio.
-- A cooperativa de cada linha é gravada com o nome do cadastro (maiúsculas/minúsculas iguais às do cadastro).
-- O rateio por cooperativa (percentual) continua igual.
do $mig$
declare d text := pg_get_functiondef('public.pagar_salvar(jsonb)'::regprocedure);
  a text := $a$  if v_rat is not null then
    select array_agg(nome order by ord)$a$;
  b text := $b$
  if v_rat is not null and exists (select 1 from jsonb_array_elements(v_rat) e where nullif(trim(e->>'placa'),'') is not null) then
    -- rateio POR PLACA (NF com várias placas): cada linha tem placa e valor; a cooperativa pode repetir
    v_rat := (select jsonb_agg(jsonb_build_object(
                 'placa', nullif(upper(regexp_replace(coalesce(e->>'placa',''),'[^A-Za-z0-9]','','g')),''),
                 'cooperativa', (select coalesce(min(c.nome), x.n) from (select nullif(regexp_replace(trim(coalesce(e->>'cooperativa','')),'\s+',' ','g'),'') n) x
                                 left join cooperativas c on c.empresa_id = v_emp and c.nome_normalizado = upper(x.n) group by x.n),
                 'associado', nullif(regexp_replace(trim(coalesce(e->>'associado','')),'\s+',' ','g'),''),
                 'voluntario', nullif(regexp_replace(trim(coalesce(e->>'voluntario','')),'\s+',' ','g'),''),
                 'valor', round(nullif(e->>'valor','')::numeric, 2)) order by o)
                from jsonb_array_elements(v_rat) with ordinality x(e,o));
    if jsonb_array_length(v_rat) < 2 then raise exception 'O rateio por placa precisa de pelo menos duas placas.'; end if;
    if exists (select 1 from jsonb_array_elements(v_rat) e where e->>'placa' is null) then raise exception 'Rateio por placa: informe a placa de cada linha.'; end if;
    if (select count(distinct e->>'placa') from jsonb_array_elements(v_rat) e) <> jsonb_array_length(v_rat) then raise exception 'Rateio por placa: placa repetida.'; end if;
    if exists (select 1 from jsonb_array_elements(v_rat) e where e->>'cooperativa' is null) then raise exception 'Rateio por placa: informe a cooperativa de cada placa.'; end if;
    if exists (select 1 from jsonb_array_elements(v_rat) e where coalesce((e->>'valor')::numeric,0) <= 0) then raise exception 'Rateio por placa: o valor de cada placa precisa ser maior que zero.'; end if;
    select round(sum((e->>'valor')::numeric),2) into v_valor_rat from jsonb_array_elements(v_rat) e;
    if abs(v_valor_rat - v_valor) > 0.005 then
      raise exception 'Rateio por placa: as placas somam R$ % e a despesa é R$ % (precisa fechar).',
        replace(to_char(v_valor_rat,'FM999999990.00'),'.',','), replace(to_char(v_valor,'FM999999990.00'),'.',','); end if;
    v_rat := (select jsonb_agg(e || jsonb_build_object('pct', round((e->>'valor')::numeric / v_valor * 100, 4)) order by o)
                from jsonb_array_elements(v_rat) with ordinality x(e,o));
    select array_agg(nome order by primeira) into v_rat_nomes
      from (select min(e->>'cooperativa') nome, min(o) primeira from jsonb_array_elements(v_rat) with ordinality x(e,o)
             group by upper(e->>'cooperativa')) c;
    -- uma só cooperativa: ela vai na coluna cooperativa (o resultado por cooperativa lê dali)
    v_coop := case when array_length(v_rat_nomes,1) = 1 then v_rat_nomes[1] end;
    v_placa := null; v_assoc := null; v_vol := null;
  elsif v_rat is not null then
    select array_agg(nome order by ord)$b$;
begin
  if position(a in d) = 0 then raise exception 'trecho de pagar_salvar não encontrado'; end if;
  execute replace(d, a, rtrim(b, E'\n'));
end $mig$;
