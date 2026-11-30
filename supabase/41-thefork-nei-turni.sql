-- =============================================================================
-- THEFORK NEI TURNI (si esegue DOPO 40-dashboard-thefork.sql)
-- Richiesta del titolare (30/11/2026): le prenotazioni TheFork contano nei coperti del turno come
-- tutte le altre, quindi tolgono posti anche alle prenotazioni del sito. Il titolare alza i coperti
-- per turno al numero vero (Prenota → Prenotazioni dal sito).
-- · L'email di TheFork non dice l'orario: una prenotazione sta nel 1° turno finché il titolare non la
--   sposta dal cruscotto (chi ha il 50% può arrivare solo entro le 20:15: è già nel turno giusto).
-- · TheFork non avvisa degli annullamenti: il titolare la segna «annullata» dal cruscotto e i coperti
--   si liberano. Si può ripristinare.
-- · Chi ha prenotato anche dal sito per la stessa sera (stesso numero) si conta una volta sola.
-- Aggiunge due colonne a tf_email e non cancella niente. Si può rieseguire.
-- =============================================================================

alter table public.tf_email
  add column if not exists turno_mano int,              -- il turno scelto dal titolare (vuoto = 1° turno)
  add column if not exists annullata  timestamptz;      -- segnata annullata dal titolare

-- il turno in cui conta una prenotazione TheFork: quello scelto a mano se esiste ancora, altrimenti il 1°
create or replace function public.tf_turno(m int) returns int
language sql stable set search_path = public as $$
  select case when m between 1 and (select jsonb_array_length(fasce) from public.pren_impostazioni where id = 1)
              then m else 1 end
$$;

-- la stessa persona ha già una prenotazione nostra (sito o a mano) per quella sera?
create or replace function public.tf_doppia(tel text, s date) returns boolean
language sql stable set search_path = public as $$
  select tel is not null and exists (select 1 from public.pren_prenotazioni p
                                      where p.sera = s and p.telefono = tel and p.stato in ('confermata', 'arrivati'))
$$;

revoke execute on function public.tf_turno(int)        from public, anon, authenticated;
revoke execute on function public.tf_doppia(text, date) from public, anon, authenticated;

-- i coperti occupati di un turno: come in 11-prenotazioni-orari.sql, più quelli di TheFork
create or replace function public.pren_occupati_fascia(s date, k int) returns int
language sql stable set search_path = public as $$
  select (
    (select coalesce(sum(p.persone), 0)
       from public.pren_prenotazioni p, public.pren_impostazioni i
      where i.id = 1 and p.sera = s and p.stato in ('confermata', 'arrivati')
        and p.turno >= i.fasce->(k - 1)->>'dalle' and p.turno <= i.fasce->(k - 1)->>'alle')
    +
    (select coalesce(sum(t.persone), 0)
       from public.tf_email t
      where t.sera = s and t.annullata is null and public.tf_turno(t.turno_mano) = k
        and not public.tf_doppia(t.telefono, t.sera))
  )::int
$$;

revoke execute on function public.pren_occupati_fascia(date, int) from public, anon, authenticated;


-- ================= TITOLARE (col PIN) =================

-- le prenotazioni TheFork di una sera, ognuna col suo turno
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
    'turni', (select jsonb_array_length(fasce) from public.pren_impostazioni where id = 1),
    'ultimaEmail', (select max(ricevuta) from public.tf_email),
    'lista', (select coalesce(jsonb_agg(jsonb_build_object(
                  'id', t.id, 'nome', t.nome, 'telefono', t.telefono, 'persone', t.persone,
                  'sconto', t.sconto, 'ricevuta', t.ricevuta,
                  'turno', public.tf_turno(t.turno_mano),
                  'turnoScelto', t.turno_mano is not null,
                  'annullata', t.annullata is not null,
                  'doppia', public.tf_doppia(t.telefono, t.sera))
                  order by (t.annullata is not null), t.ricevuta), '[]'::jsonb)
                from public.tf_email t where t.sera = s),
    -- le sere dei prossimi 14 giorni che hanno prenotazioni TheFork (senza le annullate)
    'prossimi', (select coalesce(jsonb_agg(jsonb_build_object('sera', x.sera, 'prenotazioni', x.n, 'persone', x.p) order by x.sera), '[]'::jsonb)
                   from (select sera, count(*) as n, sum(persone) as p from public.tf_email
                          where sera between oggi and oggi + 13 and annullata is null group by sera) x));
end $$;

-- il titolare sposta una prenotazione TheFork in un turno, la segna annullata o la ripristina.
-- p_turno vuoto = non cambia il turno; p_annullata vuoto = non cambia lo stato.
create or replace function public.tf_segna(p_pin text, p_id text, p_turno int, p_annullata boolean) returns jsonb
language plpgsql volatile security definer set search_path = public as $$
declare
  n int;
begin
  perform public.pr_controlla_pin(p_pin);
  if p_turno is not null
     and p_turno not between 1 and (select jsonb_array_length(fasce) from public.pren_impostazioni where id = 1) then
    raise exception 'Turno non valido' using hint = 'turno';
  end if;
  update public.tf_email
     set turno_mano = coalesce(p_turno, turno_mano),
         annullata  = case when p_annullata is null then annullata
                           when p_annullata then coalesce(annullata, now())
                           else null end
   where id = p_id;
  get diagnostics n = row_count;
  if n = 0 then
    raise exception 'Prenotazione TheFork non trovata' using hint = 'non_trovata';
  end if;
  return jsonb_build_object('ok', true);
end $$;

grant execute on function public.tf_giorno(text, text) to anon, authenticated;
grant execute on function public.tf_segna(text, text, int, boolean) to anon, authenticated;


-- le statistiche da computer non contano le prenotazioni TheFork segnate annullate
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
                 'annullate', coalesce(t.annullate, 0)) order by s.g), '[]'::jsonb)
                 from (select d::date as g from generate_series(p_dal::timestamp, p_al::timestamp, interval '1 day') d) s
                 left join (select sera, count(*) filter (where annullata is null) as pren,
                                   sum(persone) filter (where annullata is null) as persone,
                                   sum(persone) filter (where annullata is null and sconto >= 50) as p50,
                                   sum(persone) filter (where annullata is null and sconto between 1 and 49) as p30,
                                   sum(persone) filter (where annullata is null and sconto <= 0) as p0,
                                   count(*) filter (where annullata is null and sconto >= 50) as n50,
                                   count(*) filter (where annullata is not null) as annullate
                              from public.tf_email where sera between p_dal and p_al group by sera) t on t.sera = s.g));
end $$;

grant execute on function public.dash_thefork(text, date, date) to anon, authenticated;

notify pgrst, 'reload schema';
