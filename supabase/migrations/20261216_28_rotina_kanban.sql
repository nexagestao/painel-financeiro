-- Rotina: quadro Kanban. Guarda só o que está "em andamento" ou "travado"; sem linha = a fazer (ou feito).
-- Só cria uma tabela nova; não altera nada que já existe.
create table if not exists public.rotina_andamento (
  id uuid primary key default gen_random_uuid(),
  empresa_id uuid not null references public.empresas(id),
  chave text not null check (length(chave) <= 80),
  tarefa_id uuid references public.rotina_tarefas(id) on delete cascade,
  status text not null check (status in ('andamento','travado')),
  por_nome text,
  em timestamptz not null default now(),
  unique (empresa_id, chave)
);
create index if not exists rotina_andamento_tarefa_idx on public.rotina_andamento(tarefa_id);

create or replace function public.rotina_andamento_autor() returns trigger
language plpgsql set search_path to 'public' as $f$
begin
  new.por_nome := (select nome from usuarios where id = auth.uid());
  new.em := now();
  return new;
end $f$;
drop trigger if exists trg_rotina_andamento_autor on public.rotina_andamento;
create trigger trg_rotina_andamento_autor before insert or update on public.rotina_andamento for each row execute function public.rotina_andamento_autor();

alter table public.rotina_andamento enable row level security;
revoke all on public.rotina_andamento from anon;
grant select, insert, update, delete on public.rotina_andamento to authenticated;
drop policy if exists rotina_andamento_operar on public.rotina_andamento;
create policy rotina_andamento_operar on public.rotina_andamento for all to authenticated
  using (pode_operar_bordero() and empresa_id in (select empresas_do_usuario()))
  with check (pode_operar_bordero() and empresa_id in (select empresas_do_usuario()));
