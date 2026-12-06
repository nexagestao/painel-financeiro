-- ===== Contas a Pagar: documentos do Google Drive (NF, comprovante, boleto, recibo) =====
-- Um script no Google Drive envia de hora em hora a lista de arquivos da pasta
-- "02 - Contas a Pagar" (só nome, id e link; nada é movido ou alterado no Drive).
-- O nome segue AAAA-MM-DD_Fornecedor_Valor_[Placa]_Tipo[Número]_[complemento].ext
-- e é lido aqui. Vínculo automático só quando há UM único título compatível:
--  * NF / CTe / Boleto / Fatura: mesmo valor e vencimento até ±5 dias (ou mesmo nº de NF);
--  * Comprovante: mesmo valor do título ou de um pagamento dele, até ±5 dias;
--  * Recibo (ajuda de custo / reembolso, pró-labore): mesma pessoa e data até ±5 dias,
--    mesmo com valor diferente (fica o aviso para conferir).
-- Efeito: NF/CTe/Recibo/Fatura → anexo do título (se vazio), nº da NF, documento "Recebido";
-- Boleto → anexo (se vazio); Comprovante → comprovante do pagamento (ou do próximo
-- pagamento registrado). Nunca troca anexo/comprovante já preenchido.

create table if not exists public.pagar_documentos_drive (
  id uuid primary key default gen_random_uuid(),
  empresa_id uuid not null references public.empresas(id),
  drive_id text not null,
  nome text not null,
  url text not null,
  mime text,
  pasta text,
  modificado timestamptz,
  data_doc date,
  fornecedor_txt text,
  valor numeric(14,2),
  placa text,
  tipo text not null default 'Outro' check (tipo in ('NF','Comprovante','Boleto','Fatura','Recibo','Outro')),
  numero text,
  status text not null default 'pendente' check (status in ('pendente','vinculado','ignorado')),
  titulo_id uuid references public.titulos_pagar(id),
  pagamento_id uuid references public.pagar_pagamentos(id),
  vinculo text check (vinculo in ('auto','manual')),
  aviso text,
  ignorado_motivo text,
  vinculado_em timestamptz,
  vinculado_por uuid,
  created_at timestamptz not null default now(),
  updated_at timestamptz not null default now(),
  unique (empresa_id, drive_id)
);
create index if not exists pagar_documentos_drive_titulo on public.pagar_documentos_drive(titulo_id);
alter table public.pagar_documentos_drive enable row level security;
drop policy if exists pagar_documentos_drive_admin_sel on public.pagar_documentos_drive;
create policy pagar_documentos_drive_admin_sel on public.pagar_documentos_drive for select
  using (is_admin() and empresa_id in (select empresas_do_usuario()));
drop trigger if exists aud_pagar_documentos_drive on public.pagar_documentos_drive;
create trigger aud_pagar_documentos_drive after insert or update or delete on public.pagar_documentos_drive
  for each row execute function auditar();

-- normaliza texto para comparar nomes (sem acento, só letras/números, maiúsculo)
create or replace function public.drive__norm(t text) returns text language sql immutable as $$
  select trim(regexp_replace(upper(translate(coalesce(t,''),
    'áàâãäéèêëíìîïóòôõöúùûüçÁÀÂÃÄÉÈÊËÍÌÎÏÓÒÔÕÖÚÙÛÜÇ', 'aaaaaeeeeiiiiooooouuuucAAAAAEEEEIIIIOOOOOUUUUC')), '[^A-Z0-9]+', ' ', 'g'))
$$;
-- palavras significativas (3+ letras, sem "LTDA", "DE"...)
create or replace function public.drive__palavras(t text) returns text[] language sql immutable as $$
  select coalesce(array_agg(distinct w), '{}') from unnest(string_to_array(drive__norm(t), ' ')) w
   where length(w) >= 3 and w !~ '^[0-9]+$'
     and w not in ('LTDA','EIRELI','EPP','DAS','DOS','CIA','PROLABORE','VIAGEM','EMPRESTIMO','PRO','LABORE')
$$;
-- fornecedor do arquivo é compatível com o do título quando têm ao menos uma palavra em comum
create or replace function public.drive__forn_ok(p_arq text, p_tit text) returns boolean language sql immutable as $$
  select drive__palavras(p_arq) && drive__palavras(p_tit)
$$;

-- lê o nome do arquivo
create or replace function public.drive__ler_nome(p_nome text,
  out data_doc date, out fornecedor_txt text, out valor numeric, out placa text, out tipo text, out numero text)
language plpgsql immutable as $$
declare m text[]; tok text; resto text[]; b text; v_nome text;
begin
  tipo := 'Outro';
  -- (no Postgres, misturar quantificador "preguiçoso" e "guloso" muda a regex inteira: só gulosos aqui)
  v_nome := regexp_replace(coalesce(p_nome,''), '\.[A-Za-z0-9]{2,5}$', '');
  m := regexp_match(v_nome, '^([0-9]{4}-[0-9]{2}-[0-9]{2})_(.+)_([0-9]{1,3}(?:\.[0-9]{3})*,[0-9]{2})(?:_(.*))?$');
  if m is null then return; end if;
  begin data_doc := m[1]::date; exception when others then data_doc := null; end;
  fornecedor_txt := replace(m[2], '_', ' ');
  valor := replace(replace(m[3], '.', ''), ',', '.')::numeric;
  resto := string_to_array(coalesce(m[4],''), '_');
  foreach tok in array resto loop
    b := upper(tok);
    if b ~ '^[A-Z]{3}[0-9][A-Z0-9][0-9]{2}$' then placa := b;
    elsif b ~ '^(NFSE|NFE|NF|CTE)[0-9]+$' then numero := coalesce(numero, regexp_replace(b, '^(NFSE|NFE|NF|CTE)', ''));
      if tipo = 'Outro' then tipo := 'NF'; end if;
    elsif b = 'COMPROVANTE' then tipo := 'Comprovante';
    elsif b = 'RECIBO' and tipo <> 'Comprovante' then tipo := 'Recibo';
    elsif b = 'BOLETO' and tipo = 'Outro' then tipo := 'Boleto';
    elsif b = 'FATURA' and tipo = 'Outro' then tipo := 'Fatura';
    elsif b = 'RELATORIO' and tipo <> 'Comprovante' then tipo := 'Outro'; numero := null; exit;
    end if;
  end loop;
end $$;

-- títulos candidatos para um documento
create or replace function public.drive__candidatos(p_doc uuid)
returns table(titulo_id uuid, pagamento_id uuid, valor_igual boolean, dist int)
language sql stable set search_path to 'public' as $$
  with d as (select * from pagar_documentos_drive where id = p_doc)
  select t.id, pg.id, (t.valor_previsto = d.valor or pg.id is not null), abs(t.vencimento - d.data_doc)
    from d join titulos_pagar t on t.empresa_id = d.empresa_id and t.controle_pagamentos and t.status <> 'Cancelado'
    left join lateral (select x.id from pagar_pagamentos x where x.titulo_id = t.id and not x.estornado
                         and d.tipo = 'Comprovante' and (x.valor_total = d.valor or x.valor_principal = d.valor)
                         and abs(x.data_pagamento - d.data_doc) <= 5
                       order by abs(x.data_pagamento - d.data_doc) limit 1) pg on true
   where d.data_doc is not null and drive__forn_ok(d.fornecedor_txt, t.fornecedor)
     and (
       (d.tipo = 'Recibo' and abs(t.vencimento - d.data_doc) <= 5)
       or (d.tipo = 'Comprovante' and (pg.id is not null or (t.valor_previsto = d.valor and abs(t.vencimento - d.data_doc) <= 5)))
       or (d.tipo in ('NF','Boleto','Fatura') and ((t.valor_previsto = d.valor and abs(t.vencimento - d.data_doc) <= 5)
             or (d.numero is not null and t.nota_fiscal is not null and ltrim(regexp_replace(t.nota_fiscal,'\D','','g'),'0') = ltrim(d.numero,'0'))))
     )
$$;

-- aplica o documento ao título/pagamento (não sobrescreve o que já existe)
create or replace function public.drive__aplicar(p_doc uuid) returns void
language plpgsql security definer set search_path to 'public' as $$
declare d pagar_documentos_drive%rowtype; v_pg uuid;
begin
  select * into d from pagar_documentos_drive where id = p_doc;
  if d.titulo_id is null then return; end if;
  perform set_config('nexa.interno','1',true);
  if d.tipo in ('NF','Recibo','Fatura') then
    update titulos_pagar set anexo_url = coalesce(anexo_url, d.url),
      nota_fiscal = coalesce(nota_fiscal, case when d.tipo = 'NF' then d.numero end),
      doc_situacao = 'Recebido', etapa = case when etapa = 'Aguardando NF' then null else etapa end
     where id = d.titulo_id;
  elsif d.tipo = 'Boleto' then
    update titulos_pagar set anexo_url = coalesce(anexo_url, d.url) where id = d.titulo_id;
  elsif d.tipo = 'Comprovante' then
    v_pg := coalesce(d.pagamento_id, (select x.id from pagar_pagamentos x where x.titulo_id = d.titulo_id and not x.estornado
              and x.comprovante_url is null order by (x.valor_total = d.valor or x.valor_principal = d.valor) desc,
              abs(x.data_pagamento - coalesce(d.data_doc, x.data_pagamento)) limit 1));
    if v_pg is not null then
      update pagar_pagamentos set comprovante_url = coalesce(comprovante_url, d.url) where id = v_pg;
      update pagar_documentos_drive set pagamento_id = v_pg where id = d.id;
    end if;
  end if;
  perform set_config('nexa.interno','0',true);
end $$;

-- tenta vincular sozinho os pendentes (só com candidato único)
create or replace function public.drive__casar_auto(p_emp uuid) returns int
language plpgsql security definer set search_path to 'public' as $$
declare d record; c record; n int; v_ok int := 0; v_tit uuid; v_pg uuid; v_aviso text;
begin
  for d in select * from pagar_documentos_drive where empresa_id = p_emp and status = 'pendente' and data_doc is not null loop
    select count(*) into n from drive__candidatos(d.id);
    v_tit := null; v_pg := null;
    if n = 1 then
      select * into c from drive__candidatos(d.id);
      v_tit := c.titulo_id; v_pg := c.pagamento_id;
    elsif n > 1 then
      -- desempate 1: comprovante com um único pagamento de mesmo valor perto da data
      select count(*) into n from drive__candidatos(d.id) x where x.pagamento_id is not null;
      if n = 1 then
        select * into c from drive__candidatos(d.id) x where x.pagamento_id is not null; v_tit := c.titulo_id; v_pg := c.pagamento_id;
      else
        -- desempate 2: um único com valor igual até ±5 dias
        select count(*) into n from drive__candidatos(d.id) x where x.valor_igual and x.dist <= 5;
        if n = 1 then select * into c from drive__candidatos(d.id) x where x.valor_igual and x.dist <= 5; v_tit := c.titulo_id; v_pg := c.pagamento_id; end if;
      end if;
    end if;
    if v_tit is not null then
      select case when t.valor_previsto <> d.valor and v_pg is null
                  then 'Valor do arquivo ('||to_char(d.valor,'FM999G999G990D00')||') diferente do título ('||to_char(t.valor_previsto,'FM999G999G990D00')||')' end
        into v_aviso from titulos_pagar t where t.id = v_tit;
      update pagar_documentos_drive set status = 'vinculado', vinculo = 'auto', titulo_id = v_tit, pagamento_id = v_pg,
        aviso = v_aviso, vinculado_em = now(), updated_at = now() where id = d.id;
      perform drive__aplicar(d.id);
      v_ok := v_ok + 1;
    end if;
  end loop;
  return v_ok;
end $$;

-- recebe a lista de arquivos (interna: usada pela sincronização)
create or replace function public.drive__importar(p_emp uuid, p jsonb) returns jsonb
language plpgsql security definer set search_path to 'public' as $$
declare f jsonb; r record; n_aut int;
begin
  for f in select * from jsonb_array_elements(coalesce(p->'files','[]')) loop
    select * into r from drive__ler_nome(f->>'name');
    continue when r.data_doc is null or r.data_doc < date '2026-11-15';
    insert into pagar_documentos_drive(empresa_id, drive_id, nome, url, mime, pasta, modificado, data_doc, fornecedor_txt, valor, placa, tipo, numero)
    values (p_emp, f->>'id', f->>'name', f->>'url', f->>'mime', f->>'folder', nullif(f->>'modified','')::timestamptz,
            r.data_doc, r.fornecedor_txt, r.valor, r.placa, r.tipo, r.numero)
    on conflict (empresa_id, drive_id) do update set
      nome = excluded.nome, url = excluded.url, mime = excluded.mime, pasta = excluded.pasta, modificado = excluded.modificado,
      data_doc = excluded.data_doc, fornecedor_txt = excluded.fornecedor_txt, valor = excluded.valor, placa = excluded.placa,
      tipo = excluded.tipo, numero = excluded.numero, updated_at = now()
      where pagar_documentos_drive.nome is distinct from excluded.nome or pagar_documentos_drive.url is distinct from excluded.url;
  end loop;
  n_aut := drive__casar_auto(p_emp);
  insert into sync_log(origem, resumo) values ('drive_cap', jsonb_build_object('arquivos', jsonb_array_length(coalesce(p->'files','[]')),
    'vinculados_auto', n_aut, 'pendentes', (select count(*) from pagar_documentos_drive where empresa_id = p_emp and status = 'pendente')));
  return jsonb_build_object('ok', true, 'vinculados_auto', n_aut);
end $$;

-- chamada pelo script do Google Drive (chave própria, guardada só como hash)
create or replace function public.drive_sync(p_token text, p jsonb) returns jsonb
language plpgsql security definer set search_path to 'public' as $$
begin
  if not exists (select 1 from sync_tokens where nome = 'drive_cap' and token_hash = encode(sha256(convert_to(p_token,'UTF8')),'hex')) then
    raise exception 'token invalido';
  end if;
  return drive__importar('afa74427-da67-4f1b-9789-bd8d7937284e', p);
end $$;

-- administrador gera (ou troca) a chave do script; o valor só aparece nessa hora
create or replace function public.drive_gerar_token() returns text
language plpgsql security definer set search_path to 'public' as $$
declare v text := encode(gen_random_bytes(24),'hex');
begin
  if not pagar_pode_operar('afa74427-da67-4f1b-9789-bd8d7937284e') then raise exception 'Sem permissão.'; end if;
  delete from sync_tokens where nome = 'drive_cap';
  insert into sync_tokens(nome, token_hash) values ('drive_cap', encode(sha256(convert_to(v,'UTF8')),'hex'));
  return v;
end $$;

create or replace function public.drive_vincular(p_doc uuid, p_titulo uuid) returns void
language plpgsql security definer set search_path to 'public' as $$
declare d pagar_documentos_drive%rowtype; t titulos_pagar%rowtype;
begin
  select * into d from pagar_documentos_drive where id = p_doc for update;
  if not found then raise exception 'Documento não encontrado.'; end if;
  if not pagar_pode_operar(d.empresa_id) then raise exception 'Sem permissão.'; end if;
  select * into t from titulos_pagar where id = p_titulo and empresa_id = d.empresa_id;
  if not found or not t.controle_pagamentos then raise exception 'Título não encontrado no Contas a Pagar.'; end if;
  if t.status = 'Cancelado' then raise exception 'Título cancelado.'; end if;
  update pagar_documentos_drive set status = 'vinculado', vinculo = 'manual', titulo_id = p_titulo, pagamento_id = null,
    aviso = null, ignorado_motivo = null, vinculado_em = now(), vinculado_por = auth.uid(), updated_at = now() where id = p_doc;
  perform drive__aplicar(p_doc);
end $$;

create or replace function public.drive_desvincular(p_doc uuid) returns void
language plpgsql security definer set search_path to 'public' as $$
declare d pagar_documentos_drive%rowtype;
begin
  select * into d from pagar_documentos_drive where id = p_doc for update;
  if not found then raise exception 'Documento não encontrado.'; end if;
  if not pagar_pode_operar(d.empresa_id) then raise exception 'Sem permissão.'; end if;
  perform set_config('nexa.interno','1',true);
  if d.titulo_id is not null then
    update titulos_pagar set anexo_url = null where id = d.titulo_id and anexo_url = d.url;
    update pagar_pagamentos set comprovante_url = null where titulo_id = d.titulo_id and comprovante_url = d.url;
  end if;
  perform set_config('nexa.interno','0',true);
  update pagar_documentos_drive set status = 'pendente', vinculo = null, titulo_id = null, pagamento_id = null, aviso = null,
    ignorado_motivo = null, vinculado_em = null, vinculado_por = auth.uid(), updated_at = now() where id = p_doc;
end $$;

create or replace function public.drive_ignorar(p_doc uuid, p_motivo text) returns void
language plpgsql security definer set search_path to 'public' as $$
declare d pagar_documentos_drive%rowtype;
begin
  select * into d from pagar_documentos_drive where id = p_doc for update;
  if not found then raise exception 'Documento não encontrado.'; end if;
  if not pagar_pode_operar(d.empresa_id) then raise exception 'Sem permissão.'; end if;
  if d.status = 'vinculado' then raise exception 'Desvincule antes de ignorar.'; end if;
  update pagar_documentos_drive set status = case when p_motivo is null then 'pendente' else 'ignorado' end,
    ignorado_motivo = nullif(trim(p_motivo),''), vinculado_por = auth.uid(), updated_at = now() where id = p_doc;
end $$;

-- comprovante que chegou antes do pagamento: entra quando o pagamento é registrado
create or replace function public.drive__pagamento_novo() returns trigger
language plpgsql security definer set search_path to 'public' as $$
declare d record;
begin
  if new.comprovante_url is null and not new.estornado then
    select * into d from pagar_documentos_drive where titulo_id = new.titulo_id and status = 'vinculado'
       and tipo = 'Comprovante' and pagamento_id is null
     order by (valor = new.valor_total or valor = new.valor_principal) desc, abs(coalesce(data_doc,new.data_pagamento) - new.data_pagamento) limit 1;
    if found then
      update pagar_pagamentos set comprovante_url = d.url where id = new.id;
      update pagar_documentos_drive set pagamento_id = new.id, updated_at = now() where id = d.id;
    end if;
  end if;
  return null;
end $$;
drop trigger if exists drive_pagamento_novo on public.pagar_pagamentos;
create trigger drive_pagamento_novo after insert on public.pagar_pagamentos for each row execute function drive__pagamento_novo();

revoke all on function public.drive__importar(uuid, jsonb) from public, anon, authenticated;
revoke all on function public.drive__casar_auto(uuid) from public, anon, authenticated;
revoke all on function public.drive__aplicar(uuid) from public, anon, authenticated;
revoke all on function public.drive__candidatos(uuid) from public, anon;
revoke all on function public.drive__pagamento_novo() from public, anon, authenticated;
grant execute on function public.drive_sync(text, jsonb) to anon, authenticated;
revoke all on function public.drive_gerar_token() from public, anon;
revoke all on function public.drive_vincular(uuid, uuid) from public, anon;
revoke all on function public.drive_desvincular(uuid) from public, anon;
revoke all on function public.drive_ignorar(uuid, text) from public, anon;
grant execute on function public.drive_gerar_token() to authenticated;
grant execute on function public.drive_vincular(uuid, uuid) to authenticated;
grant execute on function public.drive_desvincular(uuid) to authenticated;
grant execute on function public.drive_ignorar(uuid, text) to authenticated;

-- coletivas: seguro RC/D&O, mensalidade de rastreamento e central de monitoramento
-- (e mensalidades rateadas): pedem cooperativa ou rateio, não placa/voluntário/associado
create or replace function public.pagar_campos_faltando(p_conta text, p_placa text, p_coop text, p_vol text, p_assoc text, p_rateio jsonb)
returns text[] language sql immutable set search_path to 'public' as $$
  select case
    when p_rateio is not null and jsonb_array_length(p_rateio) > 1 and p_conta ~ '^(2\.(1|2|3)|3\.3\.6)(\.|$)' then '{}'::text[]
    when p_conta in ('2.1.07','2.3.01','2.3.04') or p_conta ~ '^3\.3\.6(\.|$)' then
      case when nullif(trim(p_coop),'') is null then array['cooperativa'] else '{}'::text[] end
    when p_conta ~ '^2\.(1|2|3)(\.|$)' then
      array_remove(array[
        case when nullif(trim(p_placa),'') is null then 'placa' end,
        case when nullif(trim(p_coop),'') is null then 'cooperativa' end,
        case when nullif(trim(p_vol),'') is null then 'voluntário' end,
        case when nullif(trim(p_assoc),'') is null then 'associado' end], null)
    else '{}'::text[] end
$$;
