-- Conciliação: entrada pode ser Recuperação de Sinistro (2.1.06 / 2.1.99, redutoras do 2.1 Sinistro).
-- Nesse caso a placa é obrigatória. Veículo 0km: placa "0KM" e o associado.
-- Cooperativa, associado e voluntário vêm da base de placas (pela placa; no 0km, pelo associado,
-- só quando o associado tem um único par cooperativa/voluntário). O que vier preenchido não é trocado.
-- O voluntário passa a ser gravado também (titulos_receber.voluntario / titulos_pagar.voluntario).
do $mig$
declare d text := pg_get_functiondef('public.conc_classificar(uuid,jsonb)'::regprocedure);
  r text[][] := array[
    array[$a$v_placa text; v_assoc text;$a$, $b$v_placa text; v_assoc text; v_vol text;$b$],
    array[$a$      if v_placa is not null and v_coop is null then
        select cooperativa into v_coop from placas where empresa_id = p_empresa and placa = v_placa limit 1;
      end if;$a$, $b$      v_vol := nullif(trim(it->>'voluntario'),'');
      if v_conta in ('2.1.06','2.1.99') then
        if v_tipo <> 'receita' then raise exception 'Recuperação de sinistro é entrada (receita).'; end if;
        if v_placa is null then raise exception 'Recuperação de sinistro: informe a placa (veículo 0km: 0KM e o associado).'; end if;
        if v_placa = '0KM' and v_assoc is null then raise exception 'Recuperação de sinistro com veículo 0km: informe o associado.'; end if;
      end if;
      if v_placa is not null and v_placa <> '0KM' then
        v_coop  := coalesce(v_coop,  (select cooperativa from placas where empresa_id = p_empresa and placa = v_placa limit 1));
        v_assoc := coalesce(v_assoc, (select associado   from placas where empresa_id = p_empresa and placa = v_placa limit 1));
        v_vol   := coalesce(v_vol,   (select voluntario  from placas where empresa_id = p_empresa and placa = v_placa limit 1));
      elsif v_placa = '0KM' and v_assoc is not null then
        v_coop := coalesce(v_coop, (select min(cooperativa) from placas where empresa_id = p_empresa and upper(associado) = upper(v_assoc) and ativa
                                     having count(distinct (upper(coalesce(cooperativa,'')), upper(coalesce(voluntario,'')))) = 1));
        v_vol  := coalesce(v_vol,  (select min(voluntario) from placas where empresa_id = p_empresa and upper(associado) = upper(v_assoc) and ativa
                                     having count(distinct (upper(coalesce(cooperativa,'')), upper(coalesce(voluntario,'')))) = 1));
      end if;$b$],
    array[$a$if v_cls not ilike 'receita%' then raise exception 'Entrada precisa de categoria de receita (1.x); % não é.', v_conta; end if;$a$,
          $b$if v_cls not ilike 'receita%' and v_conta not in ('2.1.06','2.1.99') then raise exception 'Entrada precisa de categoria de receita (1.x) ou de recuperação de sinistro; % não é.', v_conta; end if;$b$],
    array[$a$cooperativa, placa, associado, observacao, created_by, updated_by)$a$, $b$cooperativa, placa, associado, voluntario, observacao, created_by, updated_by)$b$],
    array[$a$               v_coop, v_placa, v_assoc,
               concat_ws($a$, $b$               v_coop, v_placa, v_assoc, v_vol,
               concat_ws($b$],
    array[$a$cooperativa, placa, associado, nosso_numero,$a$, $b$cooperativa, placa, associado, voluntario, nosso_numero,$b$],
    array[$a$v_coop, v_placa, v_assoc,
               case when n_l = 1$a$, $b$v_coop, v_placa, v_assoc, v_vol,
               case when n_l = 1$b$]];
  i int;
begin
  for i in 1..array_length(r,1) loop
    if position(r[i][1] in d) = 0 then raise exception 'trecho % de conc_classificar não encontrado', i; end if;
    d := replace(d, r[i][1], r[i][2]);
  end loop;
  execute d;
end $mig$;
