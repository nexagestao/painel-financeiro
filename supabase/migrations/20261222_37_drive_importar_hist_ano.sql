-- drive__importar_hist: o campo pasta usava '2026/' fixo; passa a usar o ano da data do documento
-- (a triagem do Drive já vinculou boleto com vencimento em 2027).
CREATE OR REPLACE FUNCTION public.drive__importar_hist(p_emp uuid, p text)
 RETURNS integer LANGUAGE plpgsql SECURITY DEFINER SET search_path TO 'public'
AS $function$
declare n int;
begin
  insert into pagar_documentos_drive(empresa_id, drive_id, nome, url, mime, pasta, data_doc, fornecedor_txt, valor, placa, tipo, numero)
  select p_emp, split_part(l,'|',1), split_part(l,'|',2),
         'https://drive.google.com/file/d/'||split_part(l,'|',1)||'/view?usp=drivesdk',
         case when split_part(l,'|',2) ilike '%.xml' then 'application/xml' else 'application/pdf' end,
         to_char(r.data_doc,'YYYY')||'/'||to_char(r.data_doc,'MM')||' - '||(array['Janeiro','Fevereiro','Março','Abril','Maio','Junho','Julho','Agosto','Setembro','Outubro','Novembro','Dezembro'])[extract(month from r.data_doc)::int],
         r.data_doc, r.fornecedor_txt, r.valor, r.placa, r.tipo, r.numero
    from string_to_table(p, E'\n') l
    cross join lateral drive__ler_nome(split_part(l,'|',2)) r
   where l like '%|%' and r.data_doc is not null
  on conflict (empresa_id, drive_id) do nothing;
  get diagnostics n = row_count;
  return n;
end $function$;
