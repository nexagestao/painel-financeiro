-- ===== Contas a Pagar: base de placas (relatório do SGA) =====
-- Placa -> associado, matrícula, voluntário e cooperativa. Alimenta o preenchimento
-- automático do cadastro da despesa. Atualizada por importação do relatório do SGA
-- (com prévia), sem mudar código. Busca sempre EXATA pela placa normalizada.
create table if not exists public.placas (
  id uuid primary key default gen_random_uuid(),
  empresa_id uuid not null references public.empresas(id),
  placa text not null check (placa ~ '^[A-Z0-9]+$'),     -- só letras e números, maiúsculas
  matricula text,
  associado text,
  voluntario text,
  cooperativa text,
  ativa boolean not null default true,                     -- false = não veio no último relatório
  importacao_id uuid references public.importacoes(id),
  created_at timestamptz not null default now(),
  updated_at timestamptz not null default now(),
  updated_by uuid,
  unique (empresa_id, placa)
);
comment on table public.placas is 'Base de placas do SGA: placa -> associado, voluntário e cooperativa (busca exata)';

alter table public.placas enable row level security;
-- dados pessoais (associado): só o administrador lê; escrita só pela função de importação
create policy placas_admin_select on public.placas for select to authenticated
  using (is_admin() and empresa_id in (select empresas_do_usuario()));
-- histórico de alterações e remoções (inserções ficam resumidas em importacoes)
create trigger aud_placas after update or delete on public.placas
  for each row execute function auditar();

-- Importação (com prévia). p_linhas = [{placa, matricula, associado, voluntario, cooperativa}]
-- p_simular = true só calcula. p_inativar_ausentes = marca como inativas as placas que não vieram.
create or replace function public.placas_importar(p_empresa uuid, p_arquivo text, p_linhas jsonb,
  p_simular boolean default true, p_inativar_ausentes boolean default false)
returns jsonb language plpgsql security definer set search_path to 'public' as $$
declare
  v_imp uuid; n_novas int; n_alt int; n_iguais int; n_aus int; n_sem int; n_conf int; n_fmt int;
  n_coop int; n_vol int; res jsonb;
begin
  if not pagar_pode_operar(p_empresa) then raise exception 'Sem permissão para importar a base de placas.'; end if;
  if jsonb_typeof(p_linhas) <> 'array' or jsonb_array_length(p_linhas) = 0 then raise exception 'Arquivo sem linhas.'; end if;

  drop table if exists _pl; drop table if exists _conf; drop table if exists _ok;
  create temp table _pl on commit drop as
  select upper(regexp_replace(coalesce(j->>'placa',''),'[^A-Za-z0-9]','','g')) placa,
         nullif(regexp_replace(trim(j->>'matricula'),'\s+',' ','g'),'') matricula,
         nullif(regexp_replace(trim(j->>'associado'),'\s+',' ','g'),'') associado,
         nullif(regexp_replace(trim(j->>'voluntario'),'\s+',' ','g'),'') voluntario,
         nullif(regexp_replace(trim(j->>'cooperativa'),'\s+',' ','g'),'') cooperativa
    from jsonb_array_elements(p_linhas) j;

  select count(*) into n_sem from _pl where placa = '';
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
  select count(*) into n_aus from placas p where p.empresa_id = p_empresa and p.ativa
     and not exists (select 1 from _ok o where o.placa = p.placa);
  select count(*) into n_coop from (select distinct upper(cooperativa) c from _ok where cooperativa is not null) x
   where not exists (select 1 from cooperativas c where c.empresa_id = p_empresa and c.nome_normalizado = x.c);
  select count(*) into n_vol from (select distinct upper(voluntario) v from _ok where voluntario is not null) x
   where not exists (select 1 from voluntarios v where v.empresa_id = p_empresa and v.nome_normalizado = x.v);

  res := jsonb_build_object('simulado', p_simular, 'linhas', jsonb_array_length(p_linhas),
    'novas', n_novas, 'alteradas', n_alt, 'iguais', n_iguais, 'ausentes', n_aus,
    'inativar_ausentes', p_inativar_ausentes, 'sem_placa', n_sem, 'conflitantes', n_conf,
    'formato_estranho', n_fmt, 'cooperativas_novas', n_coop, 'voluntarios_novos', n_vol,
    'amostra_conflitantes', (select coalesce(jsonb_agg(placa), '[]') from (select placa from _conf limit 20) s),
    'amostra_formato', (select coalesce(jsonb_agg(placa), '[]') from (select placa from _ok where placa !~ '^[A-Z]{3}[0-9][A-Z0-9][0-9]{2}$' limit 20) s),
    'amostra_alteradas', (select coalesce(jsonb_agg(z), '[]') from (
       select jsonb_build_object('placa', o.placa,
         'antes', jsonb_build_object('associado', p.associado, 'voluntario', p.voluntario, 'cooperativa', p.cooperativa, 'ativa', p.ativa),
         'depois', jsonb_build_object('associado', o.associado, 'voluntario', o.voluntario, 'cooperativa', o.cooperativa)) z
         from _ok o join placas p on p.empresa_id = p_empresa and p.placa = o.placa
        where (p.matricula, p.associado, p.voluntario, p.cooperativa, p.ativa) is distinct from (o.matricula, o.associado, o.voluntario, o.cooperativa, true)
        limit 20) s));
  if p_simular then return res; end if;

  insert into importacoes(empresa_id, arquivo, abas, novos, atualizados, rejeitados, pendencias, status, usuario_id)
  values (p_empresa, coalesce(nullif(p_arquivo,''),'relatório SGA'), 'Base de placas (SGA)', n_novas, n_alt, n_sem + n_conf,
          case when p_inativar_ausentes then 0 else n_aus end, 'concluida', auth.uid())
  returning id into v_imp;

  -- cooperativas e voluntários que ainda não estão no cadastro (grafia do SGA, sem espaço duplo)
  insert into cooperativas(empresa_id, nome)
  select distinct on (upper(cooperativa)) p_empresa, cooperativa from _ok where cooperativa is not null
  on conflict (empresa_id, nome_normalizado) do nothing;
  insert into voluntarios(empresa_id, nome, cooperativa_id)
  select p_empresa, x.voluntario, c.id
    from (select voluntario, cooperativa, row_number() over (partition by upper(voluntario) order by count(*) desc, cooperativa) rn
            from _ok where voluntario is not null group by voluntario, cooperativa) x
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

  if p_inativar_ausentes then
    update placas p set ativa = false, updated_at = now(), updated_by = auth.uid()
     where p.empresa_id = p_empresa and p.ativa and not exists (select 1 from _ok o where o.placa = p.placa);
  end if;
  return res || jsonb_build_object('importacao_id', v_imp);
end $$;

revoke all on function public.placas_importar(uuid, text, jsonb, boolean, boolean) from public, anon;
grant execute on function public.placas_importar(uuid, text, jsonb, boolean, boolean) to authenticated;
