-- Rotina: tarefas com periodicidade e painel por pessoa. As atividades fixas viram tarefas do calendário.
-- rotina_atividades fica guardada como histórico (a tela não usa mais).
alter table public.rotina_tarefas alter column data drop not null;
alter table public.rotina_tarefas add column if not exists repete text not null default 'nao';
alter table public.rotina_tarefas add column if not exists ate date;
alter table public.rotina_tarefas drop constraint if exists rotina_tarefas_repete_ck;
alter table public.rotina_tarefas add constraint rotina_tarefas_repete_ck
  check (repete in ('nao','util','diaria','semanal','vencimento','mensal','demanda'));
comment on column public.rotina_tarefas.data is 'Dia da tarefa, ou primeiro dia quando repete. Nulo: sem dia fixo.';

-- Uma linha = um dia feito de uma tarefa que se repete. (Tarefa única usa rotina_tarefas.feito.)
create table if not exists public.rotina_tarefas_feitas (
  id uuid primary key default gen_random_uuid(),
  empresa_id uuid not null references public.empresas(id),
  tarefa_id uuid not null references public.rotina_tarefas(id) on delete cascade,
  data date not null,
  feito_por uuid,
  feito_por_nome text,
  feito_em timestamptz not null default now(),
  unique (tarefa_id, data)
);
create index if not exists rotina_tarefas_feitas_empresa_idx on public.rotina_tarefas_feitas(empresa_id);

-- Autor, hora e empresa vêm do banco, não do que a tela enviar.
create or replace function public.rotina_feita_autor() returns trigger
language plpgsql set search_path to 'public' as $f$
begin
  new.empresa_id := (select empresa_id from rotina_tarefas where id = new.tarefa_id);
  new.feito_por := auth.uid();
  new.feito_por_nome := (select nome from usuarios where id = auth.uid());
  new.feito_em := now();
  return new;
end $f$;
drop trigger if exists trg_rotina_feita_autor on public.rotina_tarefas_feitas;
create trigger trg_rotina_feita_autor before insert on public.rotina_tarefas_feitas for each row execute function public.rotina_feita_autor();

alter table public.rotina_tarefas_feitas enable row level security;
revoke all on public.rotina_tarefas_feitas from anon, authenticated;
grant select, insert, delete on public.rotina_tarefas_feitas to authenticated;
drop policy if exists rotina_tarefas_feitas_operar on public.rotina_tarefas_feitas;
create policy rotina_tarefas_feitas_operar on public.rotina_tarefas_feitas for all to authenticated
  using (pode_operar_bordero() and empresa_id in (select empresas_do_usuario()))
  with check (pode_operar_bordero() and empresa_id in (select empresas_do_usuario()));

-- Atividades fixas -> tarefas. Ficam de fora a 1 e a 7 (envio aos consultores e aviso do último dia),
-- porque o calendário já gera essas duas a cada vencimento. Começam em 16/12/2026.
insert into public.rotina_tarefas (empresa_id, titulo, responsavel, repete, data, observacao)
select a.empresa_id, a.atividade, case when a.responsavel = 'Gabi' then 'Maria Gabriela' else a.responsavel end,
  case a.frequencia when 'Diária' then 'util' when 'Semanal' then 'semanal' when 'Por vencimento' then 'vencimento'
    when 'Mensal' then 'mensal' when 'Uma vez' then 'nao' else 'demanda' end,
  case when a.frequencia = 'Diária' then date '2026-12-16'
       when a.frequencia = 'Semanal' and a.prazo = 'Sexta-feira' then date '2026-12-18'
       when a.frequencia = 'Por vencimento' then date '2026-12-20'
       when a.prazo = 'Até dia 15' then date '2027-01-15'
       when a.prazo = 'Até dia 10' then date '2027-01-10'
       when a.prazo = 'Dia 01 do mês seguinte' then date '2027-01-01' end,
  nullif(concat_ws(' · ', case when a.frequencia in ('Diária','Sob demanda') then a.prazo end, a.onde, a.observacao), '')
from public.rotina_atividades a
where a.empresa_id = 'afa74427-da67-4f1b-9789-bd8d7937284e'
  and not (a.responsavel = 'Kenia' and a.frequencia = 'Por vencimento')
  and not exists (select 1 from public.rotina_tarefas t where t.empresa_id = a.empresa_id and t.repete <> 'nao')
order by a.ordem;
