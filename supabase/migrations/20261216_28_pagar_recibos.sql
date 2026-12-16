-- Contas a Pagar: recibo de pagamento numerado (R2026-027, R2026-028...).
-- Um recibo por despesa. O número é reservado na primeira vez em que o recibo é gerado e
-- não muda mais: gerar de novo a mesma despesa devolve o mesmo número.
-- A sequência reinicia a cada ano e continua depois do maior número já usado, contando também
-- os recibos feitos à mão que já estão no Drive (pagar_documentos_drive, nome com "R2026-NNN").
-- Só cria tabela e função novas; não altera nada que já existe.

create table if not exists public.pagar_recibos (
  id uuid primary key default gen_random_uuid(),
  empresa_id uuid not null references public.empresas(id),
  titulo_id uuid not null references public.titulos_pagar(id) on delete restrict,
  ano integer not null,
  seq integer not null check (seq > 0),
  numero text generated always as ('R' || ano || '-' || lpad(seq::text, 3, '0')) stored,
  created_at timestamptz not null default now(),
  created_by uuid default auth.uid(),
  unique (titulo_id),
  unique (empresa_id, ano, seq)
);
alter table public.pagar_recibos enable row level security;
create policy pagar_recibos_select on public.pagar_recibos for select to authenticated
  using (empresa_id in (select empresas_do_usuario()));
-- sem políticas de escrita: só pela função pagar_recibo_numero

create or replace function public.pagar_recibo_numero(p_titulo uuid)
returns text language plpgsql security definer set search_path to 'public' as $$
declare
  v_emp uuid; v_num text; v_ano int; v_seq int; v_drive int;
begin
  if not is_admin() then raise exception 'Somente o administrador gera recibos.'; end if;
  select empresa_id into v_emp from titulos_pagar where id = p_titulo;
  if v_emp is null or v_emp not in (select empresas_do_usuario()) then
    raise exception 'Despesa não encontrada.';
  end if;
  select numero into v_num from pagar_recibos where titulo_id = p_titulo;
  if v_num is not null then return v_num; end if;

  v_ano := extract(year from (now() at time zone 'America/Sao_Paulo'))::int;
  perform pg_advisory_xact_lock(hashtext('pagar_recibos'), hashtext(v_emp::text || v_ano));
  select coalesce(max(seq), 0) into v_seq from pagar_recibos where empresa_id = v_emp and ano = v_ano;
  select coalesce(max((substring(nome from 'R' || v_ano || '-(\d{3,})'))::int), 0) into v_drive
    from pagar_documentos_drive where empresa_id = v_emp and nome ~ ('R' || v_ano || '-\d{3,}');
  insert into pagar_recibos (empresa_id, titulo_id, ano, seq)
    values (v_emp, p_titulo, v_ano, greatest(v_seq, v_drive) + 1)
    returning numero into v_num;
  return v_num;
end $$;
revoke all on function public.pagar_recibo_numero(uuid) from public, anon;
grant execute on function public.pagar_recibo_numero(uuid) to authenticated;
