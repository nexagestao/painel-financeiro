-- Fornecedor que não exige dados de veículo (placa, cooperativa, voluntário, associado) mesmo em
-- categoria de sinistro/assistência/rastreador. Primeiro caso: HUB (caução e pagamentos gerais).
alter table public.fornecedores add column if not exists dispensa_dados_veiculo boolean not null default false;
comment on column public.fornecedores.dispensa_dados_veiculo is 'Fornecedor cujas despesas não exigem placa, cooperativa, voluntário e associado (ex.: HUB — caução, pagamentos gerais).';
update public.fornecedores set dispensa_dados_veiculo = true where id = '987759be-de45-4de7-84d4-3d93cbc3c53e';  -- HUB (Agibens)
do $mig$
declare d text := pg_get_functiondef('public.pagar_salvar(jsonb)'::regprocedure);
  a text := 'if p ? ''voluntario'' and array_length(v_falta,1) > 0 and coalesce(current_setting(''nexa.lote_sem_obrig'', true),'''') <> ''1'' then';
  b text := 'if p ? ''voluntario'' and array_length(v_falta,1) > 0 and coalesce(current_setting(''nexa.lote_sem_obrig'', true),'''') <> ''1''
     and not exists (select 1 from fornecedores f where f.empresa_id = v_emp and f.dispensa_dados_veiculo
                      and f.nome_normalizado = upper(regexp_replace(trim(v_forn_nome), ''\s+'', '' '', ''g''))) then';
begin
  if position(a in d) = 0 then raise exception 'trecho de pagar_salvar não encontrado'; end if;
  execute replace(d, a, b);
end $mig$;
