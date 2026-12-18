-- =============================================================================
-- THEFORK: ORARIO, VIP E STATO DAL PANNELLO (si esegue DOPO 47-thefork-modifiche.sql)
-- Le email di TheFork non dicono l'orario né chi è VIP (18/12/2026). Sul PC della cassa resta aperto
-- TheFork Manager: una piccola estensione ogni 10 minuti legge le prenotazioni da oggi in avanti e le
-- manda qui (tf_pannello, con una chiave sua). Le email restano come riserva: questa funzione completa
-- le prenotazioni che ci sono già e aggiunge solo quelle che la posta non ha portato.
-- · Con l'orario la prenotazione va da sola nel turno giusto, finché non la sposti a mano.
-- · Una cancellazione vista nel pannello vale come l'email di cancellazione.
-- · Non manda nessun messaggio ai clienti: quelle aggiunte da qui non entrano in «Prenota diretto».
-- Aggiunge colonne, non cancella niente. Si può rieseguire.
--
-- LA CHIAVE si crea SOLO da qui, dall'editor SQL, e si vede una volta sola:
--     select public.tf_pannello_nuova_chiave();
-- =============================================================================

alter table public.tf_email
  add column if not exists ora            time,          -- orario del tavolo (ora di Roma), dal pannello
  add column if not exists vip_tf         boolean not null default false,   -- segnato VIP su TheFork Manager
  add column if not exists prima_visita   boolean,       -- prima volta da noi, secondo TheFork
  add column if not exists mancate        int,           -- quante volte non si è presentato di recente
  add column if not exists nota           text,          -- la richiesta scritta dal cliente
  add column if not exists tavolo         text,          -- il tavolo assegnato su TheFork, se c'è
  add column if not exists stato_tf       text,          -- RECORDED, CANCELED, NO_SHOW… com'è su TheFork
  add column if not exists turno_pannello int,           -- il turno messo dal pannello (per capire se l'hai cambiato tu)
  add column if not exists pannello       timestamptz;   -- ultimo aggiornamento arrivato dal pannello

alter table public.tf_config
  add column if not exists chiave_pannello_hash text,          -- impronta della chiave del pannello (mai la chiave)
  add column if not exists chiave_pannello_quando timestamptz,
  add column if not exists ultimo_pannello timestamptz;        -- ultimo giro dell'estensione

-- il turno di un orario: quello che lo contiene, altrimenti il più vicino (a pari distanza, il più tardi)
create or replace function public.tf_turno_di_ora(o time) returns int
language sql stable set search_path = public as $$
  select k::int
    from public.pren_impostazioni i, jsonb_array_elements(i.fasce) with ordinality f(v, k)
   where i.id = 1 and o is not null
   order by case when o between (f.v->>'dalle')::time and (f.v->>'alle')::time then 0
                 else least(abs(extract(epoch from o - (f.v->>'dalle')::time)),
                            abs(extract(epoch from o - (f.v->>'alle')::time))) end,
            k desc
   limit 1
$$;

revoke execute on function public.tf_turno_di_ora(time) from public, anon, authenticated;

-- p_righe: [{ id, quando (data e ora ISO), creata, persone, stato, sconto, nome, telefono, email,
--             vip, primaVisita, mancate, nota, tavolo }]
create or replace function public.tf_pannello(p_chiave text, p_righe jsonb) returns jsonb
language plpgsql volatile security definer set search_path = public as $$
declare
  h    text;
  r    jsonb;
  x    public.tf_email;
  rid  text;
  q    timestamptz;
  cr   timestamptz;
  s    date;
  o    time;
  n    int;
  sc   int;
  st   text;
  tel  text;
  k    int;
  adesso timestamptz := now();
  aggiornate int := 0;
  nuove      int := 0;
  rimandate  int := 0;
  annullate  int := 0;
begin
  select chiave_pannello_hash into h from public.tf_config where id = 1;
  if h is null or coalesce(p_chiave, '') = ''
     or encode(sha256(convert_to(p_chiave, 'UTF8')), 'hex') <> h then
    raise exception 'Chiave del pannello non valida' using hint = 'chiave';
  end if;
  update public.tf_config set ultimo_pannello = adesso where id = 1;

  for r in select value from jsonb_array_elements(coalesce(p_righe, '[]'::jsonb)) loop
    rid := left(nullif(trim(coalesce(r->>'id', '')), ''), 80);
    continue when rid is null;
    begin q := nullif(r->>'quando', '')::timestamptz; exception when others then q := null; end;
    continue when q is null;                                   -- senza data e ora non si tocca niente
    begin cr := nullif(r->>'creata', '')::timestamptz; exception when others then cr := null; end;
    s  := (q at time zone 'Europe/Rome')::date;
    o  := (q at time zone 'Europe/Rome')::time(0);
    st := upper(left(trim(coalesce(r->>'stato', '')), 30));
    k  := public.tf_turno_di_ora(o);
    select * into x from public.tf_email where id = rid;

    if x.id is null then
      -- la posta arriva di solito prima: una prenotazione appena fatta si lascia a lei (così «Prenota diretto»
      -- lavora come sempre). Qui entrano solo quelle che dopo mezz'ora la posta non ha portato.
      if cr is not null and cr > adesso - interval '30 minutes' then
        rimandate := rimandate + 1;
        continue;
      end if;
      tel := public.club_telefono(r->>'telefono');
      sc  := greatest(0, least(coalesce(nullif(regexp_replace(coalesce(r->>'sconto', ''), '\D', '', 'g'), '')::int, 0), 100));
      n   := greatest(1, least(coalesce(nullif(regexp_replace(coalesce(r->>'persone', ''), '\D', '', 'g'), '')::int, 2), 200));
      -- il 50% esclude per sempre quel numero, come in tf_ricevi
      if sc >= 50 and tel is not null then
        insert into public.tf_esclusi (impronta) values (public.tf_impronta(tel)) on conflict (impronta) do nothing;
      end if;
      insert into public.tf_email (id, ricevuta, nome, telefono, email, persone, promo, sconto, sera, stato, motivo)
      values (rid, coalesce(cr, adesso), left(trim(coalesce(r->>'nome', '')), 120), tel,
              nullif(lower(left(trim(coalesce(r->>'email', '')), 200)), ''), n,
              case when sc > 0 then sc || '%' else '' end, sc, s,
              'esclusa', 'arrivata dal pannello, non dalla posta')
      on conflict (id) do nothing;
      select * into x from public.tf_email where id = rid;
      continue when x.id is null;
      nuove := nuove + 1;
    else
      aggiornate := aggiornate + 1;
    end if;

    n  := greatest(1, least(coalesce(nullif(regexp_replace(coalesce(r->>'persone', ''), '\D', '', 'g'), '')::int, x.persone), 200));
    sc := greatest(0, least(coalesce(nullif(regexp_replace(coalesce(r->>'sconto', ''), '\D', '', 'g'), '')::int, x.sconto), 100));

    update public.tf_email
       set ora = o, sera = s, persone = n, sconto = sc,
           persone_prima = case when n <> x.persone then x.persone else persone_prima end,
           sera_prima    = case when s is distinct from x.sera then x.sera else sera_prima end,
           modificata    = case when n <> x.persone or s is distinct from x.sera then adesso else modificata end,
           -- cambiata la sera, il segno «arrivati / non venuti» non vale più
           stato_arrivo  = case when s is distinct from x.sera then null else stato_arrivo end,
           -- il turno segue l'orario finché non l'hai spostata tu a mano
           turno_mano     = case when x.turno_mano is null or x.turno_mano is not distinct from x.turno_pannello
                                 then coalesce(k, x.turno_mano) else x.turno_mano end,
           turno_pannello = coalesce(k, x.turno_pannello),
           vip_tf       = coalesce((r->>'vip')::boolean, false),
           prima_visita = (r->>'primaVisita')::boolean,
           mancate      = nullif(regexp_replace(coalesce(r->>'mancate', ''), '\D', '', 'g'), '')::int,
           nota         = nullif(left(trim(coalesce(r->>'nota', '')), 500), ''),
           tavolo       = nullif(left(trim(coalesce(r->>'tavolo', '')), 40), ''),
           stato_tf     = nullif(st, ''),
           pannello     = adesso
     where id = rid;

    -- cancellata su TheFork: come l'email di cancellazione (46-thefork-cancellazioni.sql)
    if st = 'CANCELED' and x.annullata_thefork is null then
      update public.tf_email
         set annullata = coalesce(annullata, adesso), annullata_thefork = adesso
       where id = rid;
      annullate := annullate + 1;
    end if;
  end loop;

  -- una prenotazione valida su TheFork che qui era finita tra i doppioni, mentre l'altra dello stesso
  -- numero per la stessa sera è stata cancellata: torna in elenco
  update public.tf_email t
     set doppione = false, annullata = null
   where t.pannello = adesso and t.stato_tf = 'RECORDED' and t.doppione and t.annullata_thefork is null
     and not exists (select 1 from public.tf_email u
                      where u.sera = t.sera and u.telefono = t.telefono and u.id <> t.id and u.annullata is null);

  return jsonb_build_object('aggiornate', aggiornate, 'nuove', nuove, 'rimandate', rimandate, 'annullate', annullate);
end $$;

grant execute on function public.tf_pannello(text, jsonb) to anon, authenticated;

-- la chiave del pannello: si crea solo dall'editor SQL e si vede una volta sola
create or replace function public.tf_pannello_nuova_chiave() returns text
language plpgsql volatile security definer set search_path = public as $$
declare k text := replace(gen_random_uuid()::text || gen_random_uuid()::text, '-', '');
begin
  update public.tf_config
     set chiave_pannello_hash = encode(sha256(convert_to(k, 'UTF8')), 'hex'), chiave_pannello_quando = now()
   where id = 1;
  return k;
end $$;

revoke execute on function public.tf_pannello_nuova_chiave() from public, anon, authenticated;


-- la tf_giorno di 47 con in più, per ogni prenotazione: 'ora', 'vipTf', 'primaVisita', 'mancate', 'nota',
-- 'tavolo'; in cima 'ultimoPannello'. Dentro il turno vanno in ordine di orario.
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
    'ultimoPannello', (select ultimo_pannello from public.tf_config where id = 1),
    'lista', (select coalesce(jsonb_agg(jsonb_build_object(
                  'id', t.id, 'nome', t.nome, 'telefono', t.telefono, 'persone', t.persone,
                  'sconto', t.sconto, 'ricevuta', t.ricevuta,
                  'ora', to_char(t.ora, 'HH24:MI'),
                  'turno', public.tf_turno(t.turno_mano),
                  'turnoScelto', t.turno_mano is not null,
                  'annullata', t.annullata is not null,
                  'annullataThefork', t.annullata_thefork is not null,
                  'arrivo', t.stato_arrivo,
                  'modificata', t.modificata,
                  'personePrima', case when t.persone_prima is distinct from t.persone then t.persone_prima end,
                  'seraPrima', case when t.sera_prima is distinct from t.sera then t.sera_prima end,
                  'vip', exists (select 1 from public.clienti_vip v where v.telefono = t.telefono),
                  'vipTf', t.vip_tf,
                  'primaVisita', t.prima_visita,
                  'mancate', t.mancate,
                  'nota', t.nota,
                  'tavolo', t.tavolo,
                  'doppia', public.tf_doppia(t.telefono, t.sera))
                  order by (t.annullata is not null), t.ora nulls last, t.ricevuta), '[]'::jsonb)
                from public.tf_email t where t.sera = s and not t.doppione),
    'vip', (select coalesce(jsonb_agg(distinct p.telefono), '[]'::jsonb)
              from public.pren_prenotazioni p join public.clienti_vip v on v.telefono = p.telefono
             where p.sera = s),
    'prossimi', (select coalesce(jsonb_agg(jsonb_build_object('sera', x.sera, 'prenotazioni', x.n, 'persone', x.p) order by x.sera), '[]'::jsonb)
                   from (select sera, count(*) as n, sum(persone) as p from public.tf_email
                          where sera between oggi and oggi + 13 and annullata is null group by sera) x),
    'prima', (select max(sera) from public.tf_email where sera < s and not doppione),
    'dopo',  (select min(sera) from public.tf_email where sera > s and not doppione));
end $$;

grant execute on function public.tf_giorno(text, text) to anon, authenticated;

notify pgrst, 'reload schema';
