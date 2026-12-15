-- =============================================================================
-- PULIZIA DELLO STORICO DEGLI OROLOGI (si esegue DOPO 48-dashboard-salute-veloce.sql)
-- Richiesta del titolare (12/12/2026): lo storico di pg_cron (cron.job_run_details) tiene ogni
-- giro di ogni orologio automatico, per sempre: circa 1.600 giri e 1,4 MB al giorno (67 MB il
-- 12/12). Alla lunga riempie lo spazio del database.
-- Ora ogni notte alle 3:23 (ora di Londra, 4:23 da noi) l'orologio «pulizia-storico-orologi»
-- cancella i giri più vecchi di 31 giorni. Non cancella MAI l'ultimo giro di ogni lavoro (quello
-- che la dashboard mostra, segnato prima in dash_orologi), e se non trova nessun giro recente
-- (orologi fermi) non tocca niente.
-- La prima pulizia si fa subito, qui. Tocca solo lo storico degli orologi: nessun dato del
-- ristorante (prenotazioni, clienti, incassi…).
-- ATTENZIONE: l'editor SQL di Supabase NON annulla i passi già fatti se uno dopo va in errore,
-- anche con begin/commit (visto il 12/12/2026). Per questo la pulizia, l'orologio e le prove
-- stanno tutti nello stesso blocco: se una prova non passa, quel blocco si annulla per intero
-- (niente cancellato, nessun orologio). La funzione resta comunque: da sola non fa niente.
-- In fondo un riepilogo di come è lo storico. Si può rieseguire.
-- =============================================================================

create or replace function public.dash_orologi_pulizia(p_giorni int default 31) returns int
language plpgsql set search_path = public as $$
declare
  primo_da_tenere bigint;
  n int;
begin
  if p_giorni is null or p_giorni < 7 then
    raise exception 'Lo storico degli orologi va tenuto almeno 7 giorni';
  end if;
  -- prima si segna l'ultimo giro di ogni lavoro: quello non si cancella mai
  perform public.dash_orologi_aggiorna();
  -- il giro più vecchio da tenere: si parte dal primo giro e si va avanti con l'indice
  select r.runid into primo_da_tenere from cron.job_run_details r
   where r.start_time >= now() - make_interval(days => p_giorni)
   order by r.runid limit 1;
  if primo_da_tenere is null then
    return 0;   -- nessun giro recente: gli orologi sono fermi, meglio non toccare niente
  end if;
  delete from cron.job_run_details r
   where r.runid < primo_da_tenere
     and not exists (select 1 from public.dash_orologi c where c.runid = r.runid);
  get diagnostics n = row_count;
  return n;
end $$;

revoke execute on function public.dash_orologi_pulizia(int) from public, anon, authenticated;


-- ======= LA PULIZIA, L'OROLOGIO E LE PROVE: un solo blocco, se una prova non passa si annulla tutto =======
do $$
declare
  prima bigint;
  ultimo_giro bigint;
  recenti bigint;
  confine bigint;
  t0 timestamptz;
  r jsonb;
  rifiutato boolean := false;
begin
  -- com'era prima
  select count(*), max(runid) into prima, ultimo_giro from cron.job_run_details;
  select count(*) into recenti from cron.job_run_details where start_time >= now() - interval '30 days';

  -- la pulizia, subito; poi ogni notte
  perform public.dash_orologi_pulizia();
  perform cron.schedule('pulizia-storico-orologi', '23 3 * * *', $c$ select public.dash_orologi_pulizia(); $c$);

  -- 1. non è rimasto niente di vecchio, tranne l'ultimo giro di ogni lavoro
  select x.runid into confine from cron.job_run_details x
   where x.start_time >= now() - interval '31 days' order by x.runid limit 1;
  if exists (select 1 from cron.job_run_details x
              where x.runid < confine and not exists (select 1 from public.dash_orologi o where o.runid = x.runid)) then
    raise exception 'PROVA 1: sono rimasti giri vecchi';
  end if;

  -- 2. i giri dell'ultimo mese ci sono ancora tutti
  if (select count(*) from cron.job_run_details where start_time >= now() - interval '30 days' and runid <= ultimo_giro)
     <> recenti then
    raise exception 'PROVA 2: è sparito un giro recente';
  end if;

  -- 3. l'ultimo giro di ogni lavoro è ancora nello storico
  if exists (select 1 from public.dash_orologi o join cron.job j on j.jobid = o.jobid
              where not exists (select 1 from cron.job_run_details x where x.runid = o.runid)) then
    raise exception 'PROVA 3: è sparito l''ultimo giro di un lavoro';
  end if;

  -- 4. la dashboard vede ancora tutto, e in fretta (anche il lavoro di ogni mese)
  t0 := clock_timestamp();
  r := public.dash_salute_dati();
  if clock_timestamp() - t0 > interval '300 milliseconds' then
    raise exception 'PROVA 4: la salute è diventata lenta';
  end if;
  if jsonb_array_length(coalesce(r -> 'orologio', '[]'::jsonb)) <> (select count(*) from cron.job) then
    raise exception 'PROVA 4b: mancano degli orologi';
  end if;
  if exists (select 1 from cron.job where jobname = 'conservazione-24-mesi') and not exists (
       select 1 from jsonb_array_elements(r -> 'orologio') o
        where o ->> 'lavoro' = 'conservazione-24-mesi' and o ->> 'ultimo' is not null) then
    raise exception 'PROVA 4c: non trovo più l''ultimo giro di conservazione-24-mesi';
  end if;

  -- 5. l'orologio della pulizia c'è ed è acceso
  if not exists (select 1 from cron.job where jobname = 'pulizia-storico-orologi' and active and schedule = '23 3 * * *') then
    raise exception 'PROVA 5: manca l''orologio pulizia-storico-orologi';
  end if;

  -- 6. meno di 7 giorni non si può
  begin
    perform public.dash_orologi_pulizia(3);
  exception when others then rifiutato := true;
  end;
  if not rifiutato then raise exception 'PROVA 6: ha accettato di tenere solo 3 giorni'; end if;

  -- 7. da fuori non si può chiamare
  if has_function_privilege('anon', 'public.dash_orologi_pulizia(int)', 'execute')
     or has_function_privilege('authenticated', 'public.dash_orologi_pulizia(int)', 'execute') then
    raise exception 'PROVA 7: la pulizia si può chiamare da fuori';
  end if;
end $$;

-- il riepilogo (solo lettura): com'è lo storico adesso
select (select count(*) from cron.job_run_details) as giri_nello_storico,
       (select min(x.start_time) from cron.job_run_details x
         where not exists (select 1 from public.dash_orologi o where o.runid = x.runid)) as storico_dal,
       (select count(distinct (x.start_time at time zone 'Europe/Rome')::date) from cron.job_run_details x
         where x.start_time >= now() - interval '31 days') as giorni_coperti,
       (select min(n) || ' / ' || max(n) from (
          select (x.start_time at time zone 'Europe/Rome')::date as g, count(*) as n from cron.job_run_details x
           where (x.start_time at time zone 'Europe/Rome')::date between public.pren_oggi() - 30 and public.pren_oggi() - 1
           group by 1) t) as giri_al_giorno_min_max,
       (select count(*) from public.dash_orologi) as ultimi_giri_tenuti,
       (select last_autovacuum from pg_stat_all_tables where schemaname = 'cron' and relname = 'job_run_details') as ultimo_riordino_automatico;
