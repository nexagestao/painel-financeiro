-- Rotina da equipe (Agibens): divisão de atividades e registro das cobranças por vencimento.
-- Só cria tabelas novas; não altera nada que já existe. Acesso: perfis Administrador e Financeiro
-- da empresa (mesma regra do borderô, pode_operar_bordero).
create table if not exists public.rotina_atividades (
  id uuid primary key default gen_random_uuid(),
  empresa_id uuid not null references public.empresas(id),
  ordem integer not null default 0,
  atividade text not null check (length(trim(atividade)) > 0),
  responsavel text not null,
  frequencia text not null check (frequencia in ('Diária','Semanal','Por vencimento','Mensal','Sob demanda','Uma vez')),
  prazo text,
  status text not null default 'A fazer' check (status in ('A fazer','Em andamento','Feito','Travado')),
  area text,
  onde text,
  observacao text,
  created_at timestamptz not null default now(),
  updated_at timestamptz not null default now(),
  updated_by uuid default auth.uid()
);
create index if not exists rotina_atividades_empresa_idx on public.rotina_atividades(empresa_id, ordem);

-- Uma linha = uma tarefa do vencimento feita. Desmarcar apaga a linha.
create table if not exists public.rotina_registros (
  id uuid primary key default gen_random_uuid(),
  empresa_id uuid not null references public.empresas(id),
  vencimento date not null,
  tipo text not null check (tipo in ('relatorio_1','relatorio_2','relatorio_3','cobranca_1','cobranca_2','cobranca_3')),
  feito_por uuid,
  feito_por_nome text,
  feito_em timestamptz not null default now(),
  unique (empresa_id, vencimento, tipo)
);

-- Tarefas avulsas, com data (aparecem no calendário, em Hoje e em Atrasadas).
create table if not exists public.rotina_tarefas (
  id uuid primary key default gen_random_uuid(),
  empresa_id uuid not null references public.empresas(id),
  titulo text not null check (length(trim(titulo)) > 0),
  responsavel text not null,
  data date not null,
  observacao text,
  feito boolean not null default false,
  feito_por uuid,
  feito_por_nome text,
  feito_em timestamptz,
  criado_por uuid,
  criado_por_nome text,
  created_at timestamptz not null default now()
);
create index if not exists rotina_tarefas_empresa_idx on public.rotina_tarefas(empresa_id, data);

-- Quem fez e quando vêm do login, não do que a tela enviar.
create or replace function public.rotina_autor() returns trigger
language plpgsql set search_path to 'public' as $f$
begin
  if auth.uid() is not null then
    if tg_table_name = 'rotina_registros' then
      new.feito_por := auth.uid();
      new.feito_por_nome := (select nome from usuarios where id = auth.uid());
      new.feito_em := now();
    else
      new.updated_by := auth.uid();
    end if;
  end if;
  if tg_table_name = 'rotina_atividades' then new.updated_at := now(); end if;
  return new;
end $f$;
drop trigger if exists trg_rotina_reg_autor on public.rotina_registros;
create trigger trg_rotina_reg_autor before insert on public.rotina_registros for each row execute function public.rotina_autor();
drop trigger if exists trg_rotina_ativ_autor on public.rotina_atividades;
create trigger trg_rotina_ativ_autor before insert or update on public.rotina_atividades for each row execute function public.rotina_autor();

create or replace function public.rotina_tarefa_autor() returns trigger
language plpgsql set search_path to 'public' as $f$
declare v_nome text := (select nome from usuarios where id = auth.uid());
begin
  if tg_op = 'INSERT' then
    new.criado_por := auth.uid(); new.criado_por_nome := v_nome; new.created_at := now();
  else
    new.criado_por := old.criado_por; new.criado_por_nome := old.criado_por_nome; new.created_at := old.created_at;
  end if;
  if not new.feito then
    new.feito_por := null; new.feito_por_nome := null; new.feito_em := null;
  elsif tg_op = 'INSERT' or not old.feito then
    new.feito_por := auth.uid(); new.feito_por_nome := v_nome; new.feito_em := now();
  else
    new.feito_por := old.feito_por; new.feito_por_nome := old.feito_por_nome; new.feito_em := old.feito_em;
  end if;
  return new;
end $f$;
drop trigger if exists trg_rotina_tarefa_autor on public.rotina_tarefas;
create trigger trg_rotina_tarefa_autor before insert or update on public.rotina_tarefas for each row execute function public.rotina_tarefa_autor();

alter table public.rotina_tarefas enable row level security;
revoke all on public.rotina_tarefas from anon;
grant select, insert, update, delete on public.rotina_tarefas to authenticated;
drop policy if exists rotina_tarefas_operar on public.rotina_tarefas;
create policy rotina_tarefas_operar on public.rotina_tarefas for all to authenticated
  using (pode_operar_bordero() and empresa_id in (select empresas_do_usuario()))
  with check (pode_operar_bordero() and empresa_id in (select empresas_do_usuario()));

alter table public.rotina_atividades enable row level security;
alter table public.rotina_registros enable row level security;
revoke all on public.rotina_atividades, public.rotina_registros from anon;
grant select, insert, update, delete on public.rotina_atividades to authenticated;
revoke all on public.rotina_registros from authenticated;
grant select, insert, delete on public.rotina_registros to authenticated;

drop policy if exists rotina_atividades_operar on public.rotina_atividades;
create policy rotina_atividades_operar on public.rotina_atividades for all to authenticated
  using (pode_operar_bordero() and empresa_id in (select empresas_do_usuario()))
  with check (pode_operar_bordero() and empresa_id in (select empresas_do_usuario()));
drop policy if exists rotina_registros_operar on public.rotina_registros;
create policy rotina_registros_operar on public.rotina_registros for all to authenticated
  using (pode_operar_bordero() and empresa_id in (select empresas_do_usuario()))
  with check (pode_operar_bordero() and empresa_id in (select empresas_do_usuario()));

-- Carga inicial: planilha "Atividades AGIBENS" de 16/12/2026.
insert into public.rotina_atividades (empresa_id, ordem, atividade, responsavel, frequencia, prazo, area, onde, observacao)
select e.id, v.* from public.empresas e, (values
  (1,'Enviar aos consultores os relatórios de vencimento e de inadimplência + boletos','Kenia','Por vencimento','1, 4 e 5 dias após o vencimento','Cobrança','SGA e WhatsApp Business',null),
  (2,'Acompanhar as devolutivas e solicitações dos consultores','Kenia','Diária','Ao longo do dia','Cobrança','WhatsApp Business',null),
  (3,'Responder os associados e as devolutivas do bot de cobrança','Kenia','Diária','Ao longo do dia','Atendimento','EZ Chat',null),
  (4,'Registrar no SGA as cobranças feitas e as informações do atendimento','Kenia','Diária','Ao longo do dia','Cobrança','SGA',null),
  (5,'Enviar boleto, 2ª via e Pix','Kenia','Sob demanda','No mesmo dia','Atendimento','SGA','Boleto original só até 5 dias corridos após o vencimento. Depois, revistoria.'),
  (6,'Enviar link de revistoria e, após aprovação, o boleto atualizado','Kenia','Sob demanda','No mesmo dia','Atendimento','Painel admin e SGA','O boleto atualizado vale 24 horas.'),
  (7,'Avisar os associados no último dia para pagar sem revistoria','Kenia','Por vencimento','5º dia após o vencimento','Cobrança','EZ Chat',null),
  (8,'Encaminhar sinistro, assistência e cadastro para o grupo certo','Kenia','Sob demanda','No mesmo dia','Atendimento','WhatsApp Business',null),
  (9,'Passar para a Gabi as pendências e os casos que precisam de decisão','Kenia','Diária','Fim do dia','Atendimento','WhatsApp',null),
  (10,'Cobrar as notas fiscais que faltam','Gabi','Mensal','Até dia 15','Documentos','E-mail e WhatsApp',null),
  (11,'Salvar notas, boletos e comprovantes na pasta do mês','Kenia','Semanal','Sexta-feira','Documentos','Google Drive',null),
  (12,'Acompanhar o e-mail financeiro e separar boletos e notas para lançar','Kenia','Diária','De manhã','Contas a pagar','E-mail financeiro',null),
  (13,'Lançar as contas a pagar','Kenia','Diária','Antes do vencimento','Contas a pagar','MGF',null),
  (14,'Atualizar a Agenda de Pagamentos e elaborar o borderô','Kenia','Diária','De manhã','Contas a pagar','Planilha de fluxo de caixa','Enviar para a Gabi conferir e liberar.'),
  (15,'Fazer a conciliação bancária','Gabi','Mensal','A definir','Fechamento','Itaú, Asaas e Hinovapay',null),
  (16,'Resolver casos escalados: desconto, negociação, Procon, cancelamento com débito','Gabi','Sob demanda','No mesmo dia','Atendimento','WhatsApp',null),
  (17,'Conferir documentos e notas fiscais dos pagamentos','Gabi','Diária','Antes de liberar o borderô','Contas a pagar','MGF e Google Drive',null),
  (18,'Conferir e liberar o borderô','Gabi','Diária','Antes de pagar','Contas a pagar','Planilha de fluxo de caixa',null),
  (19,'Fazer os pagamentos e dar baixa','Gabi','Diária','No vencimento','Contas a pagar','Itaú, MGF e Agenda de Pagamentos',null),
  (20,'Enviar à diretoria o resumo do fluxo de caixa e do borderô','Gabi','Diária','De manhã','Caixa','WhatsApp',null),
  (21,'Emitir recibos numerados','Gabi','Sob demanda','No pagamento','Contas a pagar','Google Drive',null),
  (22,'Atualizar o fluxo de caixa por jornada','Gabi','Por vencimento','Dias 05, 10, 15, 20, 25 e 30','Caixa','Planilha de fluxo de caixa',null),
  (23,'Controlar a provisão de sinistro','Gabi','Por vencimento','Dias 05, 10, 15, 20, 25 e 30','Caixa','Planilha de fluxo de caixa','Reserva de 30% do faturamento de cada jornada.'),
  (24,'Fechar a ajuda profissional e a recorrência','Gabi','Mensal','Até dia 10','Comissões','SGA','Enviar à regional até dia 11, NF até dia 15, pagar dia 20.'),
  (25,'Fechar a captação por placa','Gabi','Mensal','Dia 01 do mês seguinte','Comissões','SGA','Um fechamento por mês desde dezembro de 2026.'),
  (26,'Fechar as comissões de cadastro','Gabi','Mensal','A definir','Comissões','SGA','Só entra placa com o 1º boleto recebido.'),
  (27,'Acompanhar a inadimplência','Gabi','Mensal','A definir','Gestão','Painel de inadimplência','Meta de 5%, sempre em valor.'),
  (28,'Fazer a DRE do mês','Gabi','Mensal','A definir','Fechamento','Planilha',null),
  (29,'Enviar a documentação do mês para a contabilidade','Gabi','Mensal','A definir','Fechamento','Google Drive',null),
  (30,'Revisar os balancetes da contabilidade','Gabi','Mensal','A definir','Fechamento','Balancete',null),
  (31,'Ratear os custos da Hub por cooperativa e voluntário','Gabi','Mensal','A definir','Gestão','Nexa',null),
  (32,'Atualizar o cronograma de dívidas','Gabi','Mensal','A definir','Gestão','Planilha',null)
) as v(ordem, atividade, responsavel, frequencia, prazo, area, onde, observacao)
where e.id = 'afa74427-da67-4f1b-9789-bd8d7937284e'
  and not exists (select 1 from public.rotina_atividades a where a.empresa_id = e.id);

insert into public.rotina_registros (empresa_id, vencimento, tipo, feito_por_nome)
select e.id, date '2026-12-10', t, 'Planilha' from public.empresas e, unnest(array['cobranca_1','cobranca_2']) t
where e.id = 'afa74427-da67-4f1b-9789-bd8d7937284e'
on conflict do nothing;
