-- =============================================================================
-- STATISTICHE: IL CONTROLLO DELL'ADDEBITO THEFORK (si esegue DOPO 43-thefork-arrivi-vip.sql)
-- Richiesta del titolare (1/12/2026): confrontare i clienti che TheFork addebita con quelli che
-- ha visto arrivare davvero. dash_thefork, giorno per giorno, ora dice anche quante persone sono
-- state segnate «arrivati», «non venuti», annullate, e quante sono ancora da segnare.
-- I doppioni non si contano mai. Solo lettura: non cambia dati. Si può rieseguire.
-- =============================================================================

create or replace function public.dash_thefork(p_pin text, p_dal date, p_al date) returns jsonb
language plpgsql stable security definer set search_path = public as $$
declare
  ini date;
begin
  perform public.pr_controlla_pin(p_pin);
  if p_dal is null or p_al is null or p_al < p_dal or p_al - p_dal > 400 then
    raise exception 'Periodo non valido' using hint = 'periodo';
  end if;

  select min(sera) into ini from public.tf_email where sera is not null;

  return jsonb_build_object(
    'dal', p_dal, 'al', p_al,
    'inizio', ini,
    -- da quando il titolare segna gli arrivi di TheFork: prima di questa sera il controllo non ha senso
    'inizioArrivi', (select min(sera) from public.tf_email where stato_arrivo is not null),
    'ultimaEmail', (select max(ricevuta) from public.tf_email),
    'cassaCoperti', (select coalesce(sum(coperti), 0) from public.cassa_sere
                      where sera between greatest(p_dal, coalesce(ini, p_dal)) and p_al and ini is not null),
    'giorni', (select coalesce(jsonb_agg(jsonb_build_object(
                 'g', s.g,
                 'pren',    coalesce(t.pren, 0),
                 'persone', coalesce(t.persone, 0),
                 'p50',     coalesce(t.p50, 0),
                 'p30',     coalesce(t.p30, 0),
                 'p0',      coalesce(t.p0, 0),
                 'n50',     coalesce(t.n50, 0),
                 'annullate',  coalesce(t.annullate, 0),
                 'annPersone', coalesce(t.ann_persone, 0),        -- persone delle prenotazioni annullate
                 'arrivati',   coalesce(t.arrivati, 0),           -- persone segnate «arrivati»
                 'nArrivati',  coalesce(t.n_arrivati, 0),         -- tavoli segnati «arrivati»
                 'noshow',     coalesce(t.noshow, 0),             -- persone segnate «non venuti»
                 'daSegnare',  coalesce(t.da_segnare, 0)) order by s.g), '[]'::jsonb)   -- persone senza nessun segno
                 from (select d::date as g from generate_series(p_dal::timestamp, p_al::timestamp, interval '1 day') d) s
                 left join (select sera,
                                   count(*) filter (where annullata is null) as pren,
                                   sum(persone) filter (where annullata is null) as persone,
                                   sum(persone) filter (where annullata is null and sconto >= 50) as p50,
                                   sum(persone) filter (where annullata is null and sconto between 1 and 49) as p30,
                                   sum(persone) filter (where annullata is null and sconto <= 0) as p0,
                                   count(*) filter (where annullata is null and sconto >= 50) as n50,
                                   count(*) filter (where annullata is not null) as annullate,
                                   sum(persone) filter (where annullata is not null) as ann_persone,
                                   sum(persone) filter (where annullata is null and stato_arrivo = 'arrivati') as arrivati,
                                   count(*) filter (where annullata is null and stato_arrivo = 'arrivati') as n_arrivati,
                                   sum(persone) filter (where annullata is null and stato_arrivo = 'noshow') as noshow,
                                   sum(persone) filter (where annullata is null and stato_arrivo is null) as da_segnare
                              from public.tf_email
                             where sera between p_dal and p_al and not doppione
                             group by sera) t on t.sera = s.g));
end $$;

grant execute on function public.dash_thefork(text, date, date) to anon, authenticated;

notify pgrst, 'reload schema';
