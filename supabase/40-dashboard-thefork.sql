-- =============================================================================
-- DASHBOARD: I PRENOTATI DA THEFORK (si esegue DOPO 29-prenota-diretto.sql e 21-dashboard-statistiche.sql)
-- Il cruscotto da computer finora contava solo le prenotazioni del sito e quelle segnate a mano.
-- Qui si aggiunge la lettura delle prenotazioni TheFork, dalle email «Nuova prenotazione» che lo
-- script di Google manda già a tf_email (dal 30/10/2026): sera, persone, sconto.
-- Solo conteggi: nessun nome, telefono o email esce da questa funzione.
-- Limite: le email dicono chi ha prenotato, non chi poi ha annullato o non è venuto.
-- Non crea tabelle e non cambia dati: si può rieseguire.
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
    'inizio', ini,                                              -- la prima sera di cui abbiamo le email
    'ultimaEmail', (select max(ricevuta) from public.tf_email),
    -- i coperti di cassa delle stesse sere (solo da quando ci sono le email), per la quota di TheFork
    'cassaCoperti', (select coalesce(sum(coperti), 0) from public.cassa_sere
                      where sera between greatest(p_dal, coalesce(ini, p_dal)) and p_al and ini is not null),
    'giorni', (select coalesce(jsonb_agg(jsonb_build_object(
                 'g', s.g,
                 'pren',    coalesce(t.pren, 0),
                 'persone', coalesce(t.persone, 0),
                 'p50',     coalesce(t.p50, 0),                 -- persone col 50%
                 'p30',     coalesce(t.p30, 0),                 -- persone con uno sconto più basso (30%)
                 'p0',      coalesce(t.p0, 0),                  -- persone senza sconto
                 'n50',     coalesce(t.n50, 0)) order by s.g), '[]'::jsonb)
                 from (select d::date as g from generate_series(p_dal::timestamp, p_al::timestamp, interval '1 day') d) s
                 left join (select sera, count(*) as pren, sum(persone) as persone,
                                   sum(persone) filter (where sconto >= 50) as p50,
                                   sum(persone) filter (where sconto between 1 and 49) as p30,
                                   sum(persone) filter (where sconto <= 0) as p0,
                                   count(*) filter (where sconto >= 50) as n50
                              from public.tf_email where sera between p_dal and p_al group by sera) t on t.sera = s.g));
end $$;

grant execute on function public.dash_thefork(text, date, date) to anon, authenticated;


-- =============================================================================
-- UN SOLO ELENCO: le prenotazioni TheFork di una sera, nel cruscotto accanto a quelle del sito e
-- del telefono (richiesta del titolare, 30/11/2026). Solo da leggere: arrivi, modifiche e
-- annullamenti restano su TheFork Manager. Non tolgono posti alle prenotazioni del sito.
-- Dall'email si sanno nome, telefono, persone e sconto; l'orario e gli annullamenti no.
-- =============================================================================
create or replace function public.tf_giorno(p_pin text, p_sera text) returns jsonb
language plpgsql stable security definer set search_path = public as $$
declare
  oggi date := public.pren_oggi();
  s    date;
begin
  perform public.pr_controlla_pin(p_pin);
  begin
    s := coalesce(nullif(p_sera, '')::date, oggi);
  exception when others then
    s := oggi;
  end;
  return jsonb_build_object(
    'sera', s,
    'ultimaEmail', (select max(ricevuta) from public.tf_email),
    'lista', (select coalesce(jsonb_agg(jsonb_build_object(
                  'id', t.id, 'nome', t.nome, 'telefono', t.telefono, 'persone', t.persone,
                  'sconto', t.sconto, 'ricevuta', t.ricevuta) order by t.ricevuta), '[]'::jsonb)
                from public.tf_email t where t.sera = s),
    -- le sere dei prossimi 14 giorni che hanno prenotazioni TheFork
    'prossimi', (select coalesce(jsonb_agg(jsonb_build_object('sera', x.sera, 'prenotazioni', x.n, 'persone', x.p) order by x.sera), '[]'::jsonb)
                   from (select sera, count(*) as n, sum(persone) as p from public.tf_email
                          where sera between oggi and oggi + 13 group by sera) x));
end $$;

grant execute on function public.tf_giorno(text, text) to anon, authenticated;

notify pgrst, 'reload schema';
