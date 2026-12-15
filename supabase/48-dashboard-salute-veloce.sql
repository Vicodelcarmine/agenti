-- =============================================================================
-- DASHBOARD DA COMPUTER — LA «SALUTE» VELOCE (si esegue DOPO 21-dashboard-statistiche.sql)
-- 12/12/2026: aprendo le statistiche usciva «canceling statement due to statement timeout».
-- Colpa di dash_salute: per dire l'ultimo giro di ogni orologio automatico leggeva TUTTO lo
-- storico di pg_cron (cron.job_run_details: 67 MB, 76.000 giri, ne aggiunge circa 1.600 al
-- giorno) una volta per ogni lavoro, e da fuori il database concede solo 3 secondi. Mentre lo
-- faceva teneva occupato il database, e anche dash_riepilogo finiva in timeout.
-- Misurato il 12/12: cercando all'indietro dal giro più recente, i lavori frequenti si trovano
-- subito (0,1 ms); quello mensile (conservazione-24-mesi) era 18.630 giri indietro, 0,8 secondi
-- a database «freddo», e a fine mese sarebbe arrivato a 50.000 giri.
-- Ora:
--  · dash_orologi: una tabellina con l'ultimo giro di ogni lavoro;
--  · dash_orologi_aggiorna(): la rinfresca guardando solo gli ultimi 5.000 giri (circa 3 giorni);
--    la fa girare l'orologio «dashboard-orologi» ogni ora, al minuto 41;
--  · dash_salute guarda dal vivo solo gli ultimi 500 giri (circa 7 ore, ci stanno tutti i lavori
--    che girano almeno ogni ora); per gli altri (quello di ogni giorno, quello di ogni mese)
--    prende la tabellina, aggiornata al massimo un'ora prima.
-- Il resto della risposta di dash_salute è quello di prima. Lo storico di pg_cron non si tocca.
-- I conti stanno in dash_salute_dati (non chiamabile da fuori); dash_salute controlla il PIN.
-- In fondo ci sono le prove (installato e provato il 12/12/2026). ATTENZIONE: l'editor SQL di
-- Supabase NON annulla i passi già fatti se uno dopo va in errore, anche con begin/commit: se una
-- prova non passa, quello che sta prima resta installato. Si può rieseguire.
-- =============================================================================

begin;

-- l'ultimo giro conosciuto di ogni lavoro
create table if not exists public.dash_orologi (
  jobid    bigint primary key,
  runid    bigint not null,
  end_time timestamptz,
  status   text
);
alter table public.dash_orologi enable row level security;          -- nessuna regola: da fuori non si legge
revoke all on table public.dash_orologi from anon, authenticated;

-- rinfresca la tabellina guardando gli ultimi p_giri giri; per ogni lavoro parte dal giro più
-- recente e si ferma al primo che trova (così usa l'indice del numero del giro)
create or replace function public.dash_orologi_aggiorna(p_giri bigint default 5000) returns int
language plpgsql set search_path = public as $$
declare
  dal_giro bigint;
  n int;
begin
  select coalesce(max(runid), 0) - p_giri into dal_giro from cron.job_run_details;
  insert into public.dash_orologi as o (jobid, runid, end_time, status)
  select j.jobid, d.runid, d.end_time, d.status
    from cron.job j
    cross join lateral (select r.runid, r.end_time, r.status from cron.job_run_details r
                         where r.jobid = j.jobid and r.runid > dal_giro
                         order by r.runid desc limit 1) d
  on conflict (jobid) do update set runid = excluded.runid, end_time = excluded.end_time, status = excluded.status
   where excluded.runid >= o.runid;
  get diagnostics n = row_count;
  -- i lavori tolti non servono più
  delete from public.dash_orologi c where not exists (select 1 from cron.job j where j.jobid = c.jobid);
  return n;
end $$;

revoke execute on function public.dash_orologi_aggiorna(bigint) from public, anon, authenticated;

-- la prima volta si guarda tutto lo storico (qui, una volta sola, il tempo non conta)
select public.dash_orologi_aggiorna(1000000000000);

-- poi ogni ora
select cron.schedule('dashboard-orologi', '41 * * * *', $c$ select public.dash_orologi_aggiorna(); $c$);


create or replace function public.dash_salute_dati() returns jsonb
language plpgsql stable set search_path = public as $$
declare
  dal_giro bigint;
begin
  -- il numero dell'ultimo giro viene dall'indice: immediato anche con lo storico pieno
  select coalesce(max(runid), 0) - 500 into dal_giro from cron.job_run_details;

  return jsonb_build_object(
    'adesso', now(),
    'waCoda', (select count(*) from public.wa_uscita where stato = 'in_coda' and quando < now() - interval '30 minutes'),
    'waErrori24h', (select count(*) from public.wa_uscita where stato = 'errore' and creato > now() - interval '24 hours')
                   + (select count(*) from public.pren_prenotazioni where wa_stato = 'errore' and creato > now() - interval '24 hours'),
    'waUltimoErrore', (select errore from public.wa_uscita where stato = 'errore' order by id desc limit 1),
    'waUltimoInvio', (select max(creato) from public.wa_uscita where stato in ('inviato', 'consegnato', 'letto')),
    'waAcceso', (select whatsapp from public.pren_impostazioni where id = 1),
    'avvisiFermi', (select count(*) from public.pren_avvisi where inviato is null and creato < now() - interval '15 minutes'),
    'clubCoda', (select count(*) from public.club_messaggi where inviato is null and creato < now() - interval '30 minutes'),
    'erp', (select jsonb_build_object('collegato', chiave_hash is not null, 'creata', creata, 'ultimoInvio', ultimo_invio,
                                      'ultimoEsito', ultimo_esito) from public.erp_config where id = 1),
    'ultimaSeraCassa', (select max(sera) from public.cassa_sere),
    'oggi', public.pren_oggi(),
    -- l'ultimo giro di ogni lavoro: dal vivo se è tra gli ultimi 500, altrimenti dalla tabellina
    'orologio', (select jsonb_agg(jsonb_build_object('lavoro', j.jobname,
                          'ultimo', case when d.runid is not null then d.end_time else c.end_time end,
                          'esito',  case when d.runid is not null then d.status   else c.status   end) order by j.jobid)
                   from cron.job j
                   left join lateral (select r.runid, r.end_time, r.status from cron.job_run_details r
                                       where r.jobid = j.jobid and r.runid > dal_giro
                                       order by r.runid desc limit 1) d on true
                   left join public.dash_orologi c on c.jobid = j.jobid));
end $$;

revoke execute on function public.dash_salute_dati() from public, anon, authenticated;

-- lo stato del sistema: code ferme, errori, ultimi invii (col PIN del titolare)
create or replace function public.dash_salute(p_pin text) returns jsonb
language plpgsql stable security definer set search_path = public as $$
begin
  perform public.pr_controlla_pin(p_pin);
  return public.dash_salute_dati();
end $$;

grant execute on function public.dash_salute(text) to anon, authenticated;


-- ================= PROVE: se una non passa, non si installa niente =================
do $$
declare
  t0 timestamptz;
  r jsonb;
  quanto interval;
  rifiutato boolean := false;
begin
  -- 1. veloce: la dashboard ha 3 secondi in tutto per tante cose insieme
  t0 := clock_timestamp();
  r := public.dash_salute_dati();
  quanto := clock_timestamp() - t0;
  if quanto > interval '300 milliseconds' then
    raise exception 'PROVA 1: la salute ci mette ancora % (deve stare sotto 0,3 secondi)', quanto;
  end if;

  -- 2. un orologio per ogni lavoro
  if jsonb_array_length(coalesce(r -> 'orologio', '[]'::jsonb)) <> (select count(*) from cron.job) then
    raise exception 'PROVA 2: mancano degli orologi';
  end if;

  -- 3. whatsapp-invia gira ogni 2 minuti: il suo ultimo giro si deve trovare ed essere recente
  if exists (select 1 from cron.job where jobname = 'whatsapp-invia' and active) and not exists (
       select 1 from jsonb_array_elements(r -> 'orologio') o
        where o ->> 'lavoro' = 'whatsapp-invia'
          and ((o ->> 'ultimo')::timestamptz > now() - interval '30 minutes' or o ->> 'esito' in ('starting', 'running'))) then
    raise exception 'PROVA 3: non trovo l''ultimo giro di whatsapp-invia';
  end if;

  -- 4. ogni lavoro che ha girato almeno una volta ha il suo ultimo giro, anche quello mensile
  if exists (select 1 from cron.job j join public.dash_orologi c on c.jobid = j.jobid
              where not exists (select 1 from jsonb_array_elements(r -> 'orologio') o
                                 where o ->> 'lavoro' = j.jobname and o ->> 'esito' is not null)) then
    raise exception 'PROVA 4: un lavoro ha perso il suo ultimo giro';
  end if;
  if exists (select 1 from cron.job where jobname = 'conservazione-24-mesi') and not exists (
       select 1 from jsonb_array_elements(r -> 'orologio') o
        where o ->> 'lavoro' = 'conservazione-24-mesi' and o ->> 'ultimo' is not null) then
    raise exception 'PROVA 4b: non trovo l''ultimo giro di conservazione-24-mesi';
  end if;

  -- 5. il resto della risposta c'è ancora tutto
  if not (r ?& array['adesso', 'waCoda', 'waErrori24h', 'waUltimoErrore', 'waUltimoInvio', 'waAcceso',
                     'avvisiFermi', 'clubCoda', 'erp', 'ultimaSeraCassa', 'oggi', 'orologio']) then
    raise exception 'PROVA 5: manca qualcosa nella risposta';
  end if;

  -- 6. l'orologio che rinfresca la tabellina c'è ed è acceso
  if not exists (select 1 from cron.job where jobname = 'dashboard-orologi' and active and schedule = '41 * * * *') then
    raise exception 'PROVA 6: manca l''orologio dashboard-orologi';
  end if;

  -- 7. senza il PIN giusto non risponde
  begin
    perform public.dash_salute('pin sbagliato');
  exception when others then rifiutato := true;
  end;
  if not rifiutato then raise exception 'PROVA 7: senza PIN ha risposto'; end if;

  -- 8. da fuori: dash_salute sì, il resto no
  if has_function_privilege('anon', 'public.dash_salute_dati()', 'execute')
     or has_function_privilege('authenticated', 'public.dash_salute_dati()', 'execute')
     or has_function_privilege('anon', 'public.dash_orologi_aggiorna(bigint)', 'execute')
     or has_function_privilege('authenticated', 'public.dash_orologi_aggiorna(bigint)', 'execute')
     or has_table_privilege('anon', 'public.dash_orologi', 'select')
     or has_table_privilege('authenticated', 'public.dash_orologi', 'select') then
    raise exception 'PROVA 8: qualcosa si può chiamare o leggere da fuori';
  end if;
  if not has_function_privilege('anon', 'public.dash_salute(text)', 'execute') then
    raise exception 'PROVA 9: la dashboard non potrebbe più chiamare dash_salute';
  end if;
end $$;

notify pgrst, 'reload schema';

commit;
