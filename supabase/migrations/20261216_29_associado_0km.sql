-- Veículo 0km (ainda sem placa): os dados vêm pelo NOME DO ASSOCIADO.
-- 1) Base de placas: as linhas do relatório do SGA sem placa (0km) deixam de ser descartadas.
--    Ficam na mesma tabela com placa vazia (null), uma por associado + matrícula.
--    Só ficam de fora as linhas sem placa E sem nome.
-- 2) Despesa: placa "0KM" = veículo 0km. Vale como placa preenchida (2.1, 2.2 e 2.3).
-- 3) Rateio por placa: cada linha aceita placa ou 0KM + associado. Não pode repetir placa;
--    linhas 0KM não podem repetir o associado.

alter table public.placas alter column placa drop not null;
create unique index if not exists placas_0km_uk on public.placas (empresa_id, upper(associado), coalesce(matricula,''))
  where placa is null;
comment on column public.placas.placa is 'Placa normalizada. Vazia (null) = veículo 0km, achado pelo associado';

create or replace function public.placas_importar(p_empresa uuid, p_arquivo text, p_linhas jsonb,
  p_simular boolean default true, p_inativar_ausentes boolean default false)
returns jsonb language plpgsql security definer set search_path to 'public' as $$
declare
  v_imp uuid; n_novas int; n_alt int; n_iguais int; n_aus int; n_sem int; n_conf int; n_fmt int;
  n_coop int; n_vol int; n_zk int; n_zk_novos int; n_zk_aus int; res jsonb;
begin
  if not pagar_pode_operar(p_empresa) then raise exception 'Sem permissão para importar a base de placas.'; end if;
  if jsonb_typeof(p_linhas) <> 'array' or jsonb_array_length(p_linhas) = 0 then raise exception 'Arquivo sem linhas.'; end if;

  drop table if exists _pl; drop table if exists _conf; drop table if exists _ok; drop table if exists _zk;
  create temp table _pl on commit drop as
  select upper(regexp_replace(coalesce(j->>'placa',''),'[^A-Za-z0-9]','','g')) placa,
         nullif(regexp_replace(trim(j->>'matricula'),'\s+',' ','g'),'') matricula,
         nullif(regexp_replace(trim(j->>'associado'),'\s+',' ','g'),'') associado,
         nullif(regexp_replace(trim(j->>'voluntario'),'\s+',' ','g'),'') voluntario,
         nullif(regexp_replace(trim(j->>'cooperativa'),'\s+',' ','g'),'') cooperativa
    from jsonb_array_elements(p_linhas) j;
  -- "0KM" escrito no lugar da placa também é veículo 0km
  update _pl set placa = '' where placa in ('0KM','ZEROKM');

  -- sem placa e sem nome: não há como achar depois, fica de fora
  select count(*) into n_sem from _pl where placa = '' and associado is null;
  -- sem placa, com nome: veículo 0km (um por associado + matrícula; vale a última linha do arquivo)
  create temp table _zk on commit drop as
    select distinct on (upper(associado), coalesce(matricula,'')) * from _pl
     where placa = '' and associado is not null order by upper(associado), coalesce(matricula,'');
  select count(*) into n_zk from _zk;
  select count(*) into n_zk_novos from _zk z where not exists (select 1 from placas p where p.empresa_id = p_empresa and p.placa is null
     and upper(p.associado) = upper(z.associado) and coalesce(p.matricula,'') = coalesce(z.matricula,''));
  select count(*) into n_zk_aus from placas p where p.empresa_id = p_empresa and p.placa is null and p.ativa
     and not exists (select 1 from _zk z where upper(z.associado) = upper(p.associado) and coalesce(z.matricula,'') = coalesce(p.matricula,''));

  -- placa repetida no arquivo com dados diferentes: ambígua, não entra (nenhuma escolha automática)
  create temp table _conf on commit drop as
    select placa from _pl where placa <> '' group by placa
    having count(distinct (matricula, associado, voluntario, cooperativa)) > 1;
  select count(*) into n_conf from _conf;
  create temp table _ok on commit drop as
    select distinct on (placa) * from _pl where placa <> '' and placa not in (select placa from _conf) order by placa;
  select count(*) into n_fmt from _ok where placa !~ '^[A-Z]{3}[0-9][A-Z0-9][0-9]{2}$';

  select count(*) into n_novas from _ok o where not exists (select 1 from placas p where p.empresa_id = p_empresa and p.placa = o.placa);
  select count(*) into n_alt from _ok o join placas p on p.empresa_id = p_empresa and p.placa = o.placa
   where (p.matricula, p.associado, p.voluntario, p.cooperativa, p.ativa) is distinct from (o.matricula, o.associado, o.voluntario, o.cooperativa, true);
  n_iguais := (select count(*) from _ok) - n_novas - n_alt;
  select count(*) into n_aus from placas p where p.empresa_id = p_empresa and p.placa is not null and p.ativa
     and not exists (select 1 from _ok o where o.placa = p.placa);
  select count(*) into n_coop from (select distinct upper(cooperativa) c from (select cooperativa from _ok union all select cooperativa from _zk) u where cooperativa is not null) x
   where not exists (select 1 from cooperativas c where c.empresa_id = p_empresa and c.nome_normalizado = x.c);
  select count(*) into n_vol from (select distinct upper(voluntario) v from (select voluntario from _ok union all select voluntario from _zk) u where voluntario is not null) x
   where not exists (select 1 from voluntarios v where v.empresa_id = p_empresa and v.nome_normalizado = x.v);

  res := jsonb_build_object('simulado', p_simular, 'linhas', jsonb_array_length(p_linhas),
    'novas', n_novas, 'alteradas', n_alt, 'iguais', n_iguais, 'ausentes', n_aus,
    'inativar_ausentes', p_inativar_ausentes, 'sem_placa', n_sem, 'conflitantes', n_conf,
    'zero_km', n_zk, 'zero_km_novos', n_zk_novos, 'zero_km_ausentes', n_zk_aus,
    'formato_estranho', n_fmt, 'cooperativas_novas', n_coop, 'voluntarios_novos', n_vol,
    'amostra_conflitantes', (select coalesce(jsonb_agg(placa), '[]') from (select placa from _conf limit 20) s),
    'amostra_formato', (select coalesce(jsonb_agg(placa), '[]') from (select placa from _ok where placa !~ '^[A-Z]{3}[0-9][A-Z0-9][0-9]{2}$' limit 20) s),
    'amostra_zero_km', (select coalesce(jsonb_agg(associado), '[]') from (select associado from _zk order by associado limit 20) s),
    'amostra_alteradas', (select coalesce(jsonb_agg(z), '[]') from (
       select jsonb_build_object('placa', o.placa,
         'antes', jsonb_build_object('associado', p.associado, 'voluntario', p.voluntario, 'cooperativa', p.cooperativa, 'ativa', p.ativa),
         'depois', jsonb_build_object('associado', o.associado, 'voluntario', o.voluntario, 'cooperativa', o.cooperativa)) z
         from _ok o join placas p on p.empresa_id = p_empresa and p.placa = o.placa
        where (p.matricula, p.associado, p.voluntario, p.cooperativa, p.ativa) is distinct from (o.matricula, o.associado, o.voluntario, o.cooperativa, true)
        limit 20) s));
  if p_simular then return res; end if;

  insert into importacoes(empresa_id, arquivo, abas, novos, atualizados, rejeitados, pendencias, status, usuario_id)
  values (p_empresa, coalesce(nullif(p_arquivo,''),'relatório SGA'), 'Base de placas (SGA)', n_novas + n_zk_novos, n_alt, n_sem + n_conf,
          case when p_inativar_ausentes then 0 else n_aus + n_zk_aus end, 'concluida', auth.uid())
  returning id into v_imp;

  -- cooperativas e voluntários que ainda não estão no cadastro (grafia do SGA, sem espaço duplo)
  insert into cooperativas(empresa_id, nome)
  select distinct on (upper(cooperativa)) p_empresa, cooperativa
    from (select cooperativa from _ok union all select cooperativa from _zk) u where cooperativa is not null
  on conflict (empresa_id, nome_normalizado) do nothing;
  insert into voluntarios(empresa_id, nome, cooperativa_id)
  select p_empresa, x.voluntario, c.id
    from (select voluntario, cooperativa, row_number() over (partition by upper(voluntario) order by count(*) desc, cooperativa) rn
            from (select voluntario, cooperativa from _ok union all select voluntario, cooperativa from _zk) u
           where voluntario is not null group by voluntario, cooperativa) x
    left join cooperativas c on c.empresa_id = p_empresa and c.nome_normalizado = upper(x.cooperativa)
   where x.rn = 1
  on conflict (empresa_id, nome_normalizado) do nothing;

  insert into placas(empresa_id, placa, matricula, associado, voluntario, cooperativa, ativa, importacao_id, updated_by)
  select p_empresa, placa, matricula, associado, voluntario, cooperativa, true, v_imp, auth.uid() from _ok
  on conflict (empresa_id, placa) do update set matricula = excluded.matricula, associado = excluded.associado,
     voluntario = excluded.voluntario, cooperativa = excluded.cooperativa, ativa = true,
     importacao_id = excluded.importacao_id, updated_at = now(), updated_by = auth.uid()
   where (placas.matricula, placas.associado, placas.voluntario, placas.cooperativa, placas.ativa)
         is distinct from (excluded.matricula, excluded.associado, excluded.voluntario, excluded.cooperativa, true);

  -- veículos 0km (placa vazia), achados pelo associado + matrícula
  insert into placas(empresa_id, placa, matricula, associado, voluntario, cooperativa, ativa, importacao_id, updated_by)
  select p_empresa, null, matricula, associado, voluntario, cooperativa, true, v_imp, auth.uid() from _zk
  on conflict (empresa_id, upper(associado), coalesce(matricula,'')) where placa is null do update set
     associado = excluded.associado, voluntario = excluded.voluntario, cooperativa = excluded.cooperativa, ativa = true,
     importacao_id = excluded.importacao_id, updated_at = now(), updated_by = auth.uid()
   where (placas.associado, placas.voluntario, placas.cooperativa, placas.ativa)
         is distinct from (excluded.associado, excluded.voluntario, excluded.cooperativa, true);

  if p_inativar_ausentes then
    update placas p set ativa = false, updated_at = now(), updated_by = auth.uid()
     where p.empresa_id = p_empresa and p.ativa and p.placa is not null and not exists (select 1 from _ok o where o.placa = p.placa);
    update placas p set ativa = false, updated_at = now(), updated_by = auth.uid()
     where p.empresa_id = p_empresa and p.ativa and p.placa is null
       and not exists (select 1 from _zk z where upper(z.associado) = upper(p.associado) and coalesce(z.matricula,'') = coalesce(p.matricula,''));
  end if;
  return res || jsonb_build_object('importacao_id', v_imp);
end $$;

revoke all on function public.placas_importar(uuid, text, jsonb, boolean, boolean) from public, anon;
grant execute on function public.placas_importar(uuid, text, jsonb, boolean, boolean) to authenticated;

-- Rateio por placa: linha "0KM" (veículo sem placa) é identificada pelo associado.
do $mig$
declare d text := pg_get_functiondef('public.pagar_salvar(jsonb)'::regprocedure);
  a text := $a$if exists (select 1 from jsonb_array_elements(v_rat) e where e->>'placa' is null) then raise exception 'Rateio por placa: informe a placa de cada linha.'; end if;
    if (select count(distinct e->>'placa') from jsonb_array_elements(v_rat) e) <> jsonb_array_length(v_rat) then raise exception 'Rateio por placa: placa repetida.'; end if;$a$;
  b text := $b$if exists (select 1 from jsonb_array_elements(v_rat) e where e->>'placa' is null) then raise exception 'Rateio por placa: informe a placa de cada linha (veículo 0km: 0KM e o associado).'; end if;
    if exists (select 1 from jsonb_array_elements(v_rat) e where e->>'placa' = '0KM' and e->>'associado' is null) then raise exception 'Rateio por placa: na linha 0KM, informe o associado.'; end if;
    if (select count(distinct case when e->>'placa' = '0KM' then '0KM|'||upper(e->>'associado') else e->>'placa' end) from jsonb_array_elements(v_rat) e) <> jsonb_array_length(v_rat) then raise exception 'Rateio por placa: placa (ou associado 0km) repetida.'; end if;$b$;
begin
  if position(a in d) = 0 then raise exception 'trecho de pagar_salvar não encontrado'; end if;
  execute replace(d, a, b);
end $mig$;
