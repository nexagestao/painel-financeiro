-- Rateio por categoria: uma conta a pagar dividida entre várias categorias (contas analíticas do plano).
-- titulos_pagar.rateio_categorias = [{conta, valor, pct}] (null = sem rateio). conta_codigo continua
-- sendo uma categoria só: a parte de maior valor, para quem lê uma categoria por título.
-- A DRE, a Performance Comercial e as telas de Contas a Pagar distribuem o valor pelas partes.
-- Independe do rateio por cooperativa/placa (coluna rateio): os dois podem coexistir.

alter table public.titulos_pagar add column if not exists rateio_categorias jsonb;

-- pagar_salvar: valida e grava rateio_categorias; campos obrigatórios valem para todas as categorias do rateio.
do $mig$
declare d text := pg_get_functiondef('public.pagar_salvar(jsonb)'::regprocedure);
  r text[][] := array[
    -- 1) variáveis
    [$a$v_rat_nomes text[]; v_falta text[];$a$,
     $b$v_rat_nomes text[]; v_falta text[];
  v_rc jsonb; v_rc_soma numeric; v_rc_tem boolean := p ? 'rateio_categorias';$b$],
    -- 2) validação do rateio por categoria (logo depois da validação da categoria)
    [$a$  if nullif(p->>'departamento_id','') is not null and not exists$a$,
     $b$  if jsonb_typeof(p->'rateio_categorias') = 'array' and jsonb_array_length(p->'rateio_categorias') > 0 then
    v_rc := (select jsonb_agg(jsonb_build_object('conta', nullif(trim(e->>'conta'),''),
                                                 'valor', round(nullif(e->>'valor','')::numeric, 2)) order by o)
               from jsonb_array_elements(p->'rateio_categorias') with ordinality x(e,o));
    if jsonb_array_length(v_rc) < 2 then raise exception 'O rateio por categoria precisa de pelo menos duas categorias.'; end if;
    if exists (select 1 from jsonb_array_elements(v_rc) e
                where e->>'conta' is null
                   or not exists (select 1 from plano_contas c where c.empresa_id = v_emp and c.codigo = e->>'conta' and c.tipo = 'A' and c.ativa)) then
      raise exception 'Rateio por categoria: escolha uma categoria válida em cada linha.'; end if;
    if (select count(distinct e->>'conta') from jsonb_array_elements(v_rc) e) <> jsonb_array_length(v_rc) then
      raise exception 'Rateio por categoria: categoria repetida.'; end if;
    if exists (select 1 from jsonb_array_elements(v_rc) e where coalesce((e->>'valor')::numeric,0) <= 0) then
      raise exception 'Rateio por categoria: o valor de cada categoria precisa ser maior que zero.'; end if;
    select round(sum((e->>'valor')::numeric),2) into v_rc_soma from jsonb_array_elements(v_rc) e;
    if abs(v_rc_soma - v_valor) > 0.005 then
      raise exception 'Rateio por categoria: as categorias somam R$ % e a despesa é R$ % (precisa fechar).',
        replace(to_char(v_rc_soma,'FM999999990.00'),'.',','), replace(to_char(v_valor,'FM999999990.00'),'.',','); end if;
    v_rc := (select jsonb_agg(e || jsonb_build_object('pct', round((e->>'valor')::numeric / v_valor * 100, 4)) order by o)
               from jsonb_array_elements(v_rc) with ordinality x(e,o));
    -- categoria principal = a parte de maior valor (empate: a primeira)
    select e->>'conta' into v_conta from jsonb_array_elements(v_rc) with ordinality x(e,o)
     order by (e->>'valor')::numeric desc, o limit 1;
  end if;
  if nullif(p->>'departamento_id','') is not null and not exists$b$],
    -- 3) obrigatórios: união das categorias do rateio
    [$a$  v_falta := pagar_campos_faltando(v_conta, v_placa, v_coop, v_vol, v_assoc, v_rat);$a$,
     $b$  v_falta := pagar_campos_faltando(v_conta, v_placa, v_coop, v_vol, v_assoc, v_rat);
  if v_rc is not null then
    select array_agg(distinct f) into v_falta
      from jsonb_array_elements(v_rc) e, unnest(pagar_campos_faltando(e->>'conta', v_placa, v_coop, v_vol, v_assoc, v_rat)) f;
  end if;$b$],
    -- 4) inclusão
    [$a$conta_bancaria_id, linha_digitavel, voluntario, associado, rateio, cooperativa_rateio)$a$,
     $b$conta_bancaria_id, linha_digitavel, voluntario, associado, rateio, cooperativa_rateio, rateio_categorias)$b$],
    [$a$v_vol, v_assoc, v_rat, v_rat_nomes)$a$,
     $b$v_vol, v_assoc, v_rat, v_rat_nomes, v_rc)$b$],
    -- 5) edição (sem a chave no payload, mantém o rateio que já existe)
    [$a$rateio = v_rat, cooperativa_rateio = v_rat_nomes,$a$,
     $b$rateio = v_rat, cooperativa_rateio = v_rat_nomes,
        rateio_categorias = case when v_rc_tem then v_rc else t.rateio_categorias end,$b$],
    [$a$conta_codigo = v_conta, departamento_id$a$,
     $b$conta_codigo = case when not v_rc_tem and t.rateio_categorias is not null then t.conta_codigo else v_conta end, departamento_id$b$]
  ];
  i int;
begin
  for i in 1..array_length(r,1) loop
    if position(r[i][1] in d) = 0 then raise exception 'pagar_salvar: trecho % não encontrado', i; end if;
    d := replace(d, r[i][1], r[i][2]);
  end loop;
  execute d;
end $mig$;

-- Edição em lote: mantém o rateio por categoria; trocar a categoria em lote desfaz o rateio.
do $mig$
declare d text := pg_get_functiondef('public.pagar_lote__um(text,titulos_pagar,jsonb)'::regprocedure);
  a text := $a$'etapa', t.etapa, 'forma_pagamento', t.banco) || c;$a$;
  b text := $b$'etapa', t.etapa, 'forma_pagamento', t.banco,
        'rateio_categorias', case when c ? 'conta_codigo' then null else t.rateio_categorias end) || c;$b$;
begin
  if position(a in d) = 0 then raise exception 'pagar_lote__um: trecho não encontrado'; end if;
  execute replace(d, a, b);
end $mig$;

-- Repetição criada a partir de um título: as novas parcelas herdam o rateio por categoria.
do $mig$
declare d text := pg_get_functiondef('public.pagar_criar_serie(uuid,text,integer,integer,date,boolean,uuid[])'::regprocedure);
  a1 text := $a$cooperativa, cooperativa_rateio, rateio, voluntario,$a$;
  b1 text := $b$cooperativa, cooperativa_rateio, rateio, rateio_categorias, voluntario,$b$;
  a2 text := $a$o.cooperativa, o.cooperativa_rateio, o.rateio, o.voluntario,$a$;
  b2 text := $b$o.cooperativa, o.cooperativa_rateio, o.rateio, o.rateio_categorias, o.voluntario,$b$;
begin
  if position(a1 in d) = 0 or position(a2 in d) = 0 then raise exception 'pagar_criar_serie: trecho não encontrado'; end if;
  execute replace(replace(d, a1, b1), a2, b2);
end $mig$;
