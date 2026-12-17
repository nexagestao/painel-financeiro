-- Contas a Pagar (17/12/2026, pedido da Gabi):
-- 1) "Data prevista de pagamento" no lugar do campo Competência na tela da despesa.
--    Fica numa coluna própria (data_prevista). A competência continua existindo: sem valor, é o mês do vencimento.
-- 2) Categoria 2.2.07 "Administração de Base" (Assistência): exige só a cooperativa, como as coletivas.

alter table public.titulos_pagar add column if not exists data_prevista date;
comment on column public.titulos_pagar.data_prevista is 'Data em que se pretende pagar (pode ser diferente do vencimento)';

-- pagar_salvar: grava data_prevista quando a chave vem no payload (sem a chave, mantém o que existe).
-- Na inclusão com repetição, só a primeira parcela recebe a data prevista.
do $mig$
declare d text := pg_get_functiondef('public.pagar_salvar(jsonb)'::regprocedure);
  a text := $a$  perform set_config('nexa.interno','0',true);
  return jsonb_build_object('ok', true, 'ids', to_jsonb(v_ids), 'serie_id', v_serie);$a$;
  b text := $b$  if p ? 'data_prevista' then
    perform set_config('nexa.interno','1',true);
    update titulos_pagar set data_prevista = nullif(p->>'data_prevista','')::date
     where id = coalesce(v_id, v_ids[1]);
  end if;
  perform set_config('nexa.interno','0',true);
  return jsonb_build_object('ok', true, 'ids', to_jsonb(v_ids), 'serie_id', v_serie);$b$;
begin
  if position(a in d) = 0 then raise exception 'pagar_salvar: trecho não encontrado'; end if;
  execute replace(d, a, b);
end $mig$;

create or replace function public.pagar_campos_faltando(p_conta text, p_placa text, p_coop text, p_vol text, p_assoc text, p_rateio jsonb)
 returns text[] language sql immutable set search_path to 'public' as $function$
  select case
    when p_rateio is not null and jsonb_array_length(p_rateio) > 1 and p_conta ~ '^(2\.(1|2|3)|3\.3\.6)(\.|$)' then '{}'::text[]
    when p_conta in ('2.1.07','2.2.07','2.3.01','2.3.04') or p_conta ~ '^3\.3\.6(\.|$)' then
      case when nullif(trim(p_coop),'') is null then array['cooperativa'] else '{}'::text[] end
    when p_conta ~ '^2\.(1|2|3)(\.|$)' then
      array_remove(array[
        case when nullif(trim(p_placa),'') is null then 'placa' end,
        case when nullif(trim(p_coop),'') is null then 'cooperativa' end,
        case when nullif(trim(p_vol),'') is null then 'voluntário' end,
        case when nullif(trim(p_assoc),'') is null then 'associado' end], null)
    else '{}'::text[] end
$function$;
