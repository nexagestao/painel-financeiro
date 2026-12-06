-- ===== Contas a Pagar: unifica "Centro (legado)" e "Departamento" =====
-- Os títulos do Contas a Pagar vindos da planilha só tinham o centro (texto).
-- Cada centro vira um departamento (cadastro já existente) e o título passa
-- a apontar para ele. O texto em titulos_pagar.centro fica como estava.
insert into public.departamentos (empresa_id, nome)
select distinct t.empresa_id, trim(t.centro)
  from public.titulos_pagar t
 where t.controle_pagamentos and t.departamento_id is null and nullif(trim(t.centro),'') is not null
   and not exists (select 1 from public.departamentos d where d.empresa_id = t.empresa_id and upper(d.nome) = upper(trim(t.centro)));

select set_config('nexa.interno','1',true);
update public.titulos_pagar t set departamento_id = d.id
  from public.departamentos d
 where t.controle_pagamentos and t.departamento_id is null
   and d.empresa_id = t.empresa_id and upper(d.nome) = upper(trim(t.centro));
select set_config('nexa.interno','0',true);
