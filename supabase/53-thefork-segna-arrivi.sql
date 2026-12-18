-- =============================================================================
-- THEFORK: ARRIVATI, PERSONE VENUTE E NON PRESENTATI SEGNATI SUL PANNELLO DI THEFORK
-- (si esegue DOPO 52-thefork-pannello.sql)
-- Richiesta del titolare (18/12/2026): TheFork fa pagare i coperti prenotati. Se prenotano in 4 e vengono
-- in 3, o non vengono affatto, va scritto su TheFork Manager, altrimenti si paga anche chi non c'era.
-- Lo fa l'estensione sul PC della cassa (la stessa che legge il pannello), ogni minuto:
--   tf_uscita(chiave)            cosa c'è da scrivere su TheFork adesso
--   tf_uscita_fatto(chiave, …)   com'è andata
-- · «arrivati» (dalla cassa quando abbina il tavolo, o dalla dashboard)  → ARRIVED su TheFork
-- · i coperti del conto incassato in cassa, SOLO se meno dei prenotati    → numero di persone su TheFork
-- · «non venuti» segnato a mano                                          → NO_SHOW su TheFork
-- · dalle 23:30 ogni tavolo TheFork della sera non segnato diventa da solo «non venuti»
--   (solo se quella sera almeno un tavolo è stato segnato «arrivati»: se la cassa non ha lavorato,
--    nessuno viene dato per assente)
-- Vale dalla sera in cui l'estensione nuova chiama per la prima volta: le sere prima non si toccano.
-- Aggiunge colonne, non cancella niente. Si può rieseguire.
-- =============================================================================

alter table public.tf_email
  add column if not exists coperti_cassa      int,          -- coperti del conto incassato in cassa
  add column if not exists noshow_auto        boolean not null default false,   -- «non venuti» messo da solo alle 23:30
  add column if not exists tf_stato_mandato   text,         -- ultimo stato scritto su TheFork (ARRIVED, NO_SHOW, RECORDED)
  add column if not exists tf_persone_mandate int,          -- ultimo numero di persone scritto su TheFork
  add column if not exists tf_persone_origine int,          -- quante erano prenotate prima che lo cambiassimo noi
  add column if not exists tf_mandato         timestamptz,  -- quando
  add column if not exists tf_errore          text,         -- l'ultimo «no» di TheFork, se c'è
  add column if not exists tf_tentativi       int not null default 0;

alter table public.tf_config
  add column if not exists uscita_dal date,                           -- prima sera in cui si scrive su TheFork
  add column if not exists noshow_ora time not null default '23:30';  -- da quest'ora i non segnati sono «non venuti»

-- il controllo della chiave del pannello (la stessa di tf_pannello)
create or replace function public.tf_pannello_controlla(p_chiave text) returns void
language plpgsql stable security definer set search_path = public as $$
declare h text;
begin
  select chiave_pannello_hash into h from public.tf_config where id = 1;
  if h is null or coalesce(p_chiave, '') = ''
     or encode(sha256(convert_to(p_chiave, 'UTF8')), 'hex') <> h then
    raise exception 'Chiave del pannello non valida' using hint = 'chiave';
  end if;
end $$;

revoke execute on function public.tf_pannello_controlla(text) from public, anon, authenticated;

-- Cosa c'è da scrivere su TheFork adesso: [{ id, stato }] e [{ id, persone }] (una cosa per riga).
create or replace function public.tf_uscita(p_chiave text) returns jsonb
language plpgsql volatile security definer set search_path = public as $$
declare
  oggi date := public.pren_oggi();
  dal  date;
  ora_ns time;
begin
  perform public.tf_pannello_controlla(p_chiave);
  update public.tf_config set uscita_dal = coalesce(uscita_dal, oggi) where id = 1
    returning uscita_dal, noshow_ora into dal, ora_ns;
  dal := greatest(dal, oggi - 3);            -- non si torna indietro più di tre sere

  -- dalle 23:30 i tavoli della sera non segnati sono «non venuti»
  update public.tf_email t
     set stato_arrivo = 'noshow', noshow_auto = true, tf_tentativi = 0
   where t.sera between dal and oggi and t.annullata is null and not t.doppione
     and t.stato_arrivo is null and t.pannello is not null
     and coalesce(t.stato_tf, 'RECORDED') = 'RECORDED'
     and now() >= ((t.sera + ora_ns) at time zone 'Europe/Rome')
     and (exists (select 1 from public.tf_email u where u.sera = t.sera and u.stato_arrivo = 'arrivati')
          or exists (select 1 from public.pren_prenotazioni p where p.sera = t.sera and p.stato = 'arrivati'));

  return coalesce((
    select jsonb_agg(c.cosa order by c.sera, c.id, c.ordine)
      from (
        -- il numero di persone: i coperti della cassa, mai più dei prenotati; si scrive prima dello stato
        select t.sera, t.id, 1 as ordine, jsonb_build_object('id', t.id, 'persone', v.n) as cosa
          from public.tf_email t,
               lateral (select least(t.coperti_cassa, coalesce(t.tf_persone_origine, t.persone)) as n) v
         where t.sera between dal and oggi and t.annullata is null and not t.doppione and t.pannello is not null
           and t.tf_tentativi < 5 and t.stato_arrivo = 'arrivati' and t.coperti_cassa >= 1
           and v.n <> t.persone and v.n is distinct from t.tf_persone_mandate
        union all
        select t.sera, t.id, 2, jsonb_build_object('id', t.id, 'stato', v.s)
          from public.tf_email t,
               lateral (select case when t.stato_arrivo = 'arrivati' then 'ARRIVED'
                                    when t.stato_arrivo = 'noshow'   then 'NO_SHOW'
                                    when t.tf_stato_mandato in ('ARRIVED', 'NO_SHOW') then 'RECORDED' end as s) v
         where t.sera between dal and oggi and t.annullata is null and not t.doppione and t.pannello is not null
           and t.tf_tentativi < 5 and v.s is not null
           and v.s is distinct from t.tf_stato_mandato
           and v.s is distinct from t.stato_tf
           -- se su TheFork è già più avanti di «arrivato» (seduto, conto, uscito) non si torna indietro
           and not (v.s = 'ARRIVED' and coalesce(t.stato_tf, '') in ('PARTIALLY_ARRIVED', 'SEATED', 'BILL', 'LEFT'))
      ) c), '[]'::jsonb);
end $$;

-- Com'è andata: p_esiti = [{ id, stato | persone, ok, errore }]
create or replace function public.tf_uscita_fatto(p_chiave text, p_esiti jsonb) returns jsonb
language plpgsql volatile security definer set search_path = public as $$
declare
  r jsonb;
  n int;
  fatti int := 0;
  falliti int := 0;
begin
  perform public.tf_pannello_controlla(p_chiave);
  for r in select value from jsonb_array_elements(coalesce(p_esiti, '[]'::jsonb)) loop
    if coalesce((r->>'ok')::boolean, false) then
      n := nullif(regexp_replace(coalesce(r->>'persone', ''), '\D', '', 'g'), '')::int;
      update public.tf_email
         set tf_stato_mandato   = coalesce(nullif(upper(left(r->>'stato', 30)), ''), tf_stato_mandato),
             tf_persone_origine = case when n is not null then coalesce(tf_persone_origine, persone) else tf_persone_origine end,
             tf_persone_mandate = coalesce(n, tf_persone_mandate),
             tf_mandato = now(), tf_errore = null, tf_tentativi = 0
       where id = r->>'id';
      fatti := fatti + 1;
    else
      update public.tf_email
         set tf_errore = left(coalesce(r->>'errore', 'errore'), 300), tf_tentativi = tf_tentativi + 1
       where id = r->>'id';
      falliti := falliti + 1;
    end if;
  end loop;
  return jsonb_build_object('fatti', fatti, 'falliti', falliti);
end $$;

grant execute on function public.tf_uscita(text) to anon, authenticated;
grant execute on function public.tf_uscita_fatto(text, jsonb) to anon, authenticated;

-- arrivati / non venuti / niente: come in 43, in più fa ripartire la scrittura su TheFork
create or replace function public.tf_arrivo(p_pin text, p_id text, p_stato text) returns jsonb
language plpgsql volatile security definer set search_path = public as $$
declare
  n int;
begin
  perform public.pr_controlla_pin(p_pin);
  if coalesce(p_stato, '') not in ('', 'arrivati', 'noshow') then
    raise exception 'Stato non valido' using hint = 'stato';
  end if;
  update public.tf_email
     set stato_arrivo = nullif(p_stato, ''), noshow_auto = false, tf_tentativi = 0, tf_errore = null
   where id = p_id;
  get diagnostics n = row_count;
  if n = 0 then
    raise exception 'Prenotazione TheFork non trovata' using hint = 'non_trovata';
  end if;
  return jsonb_build_object('ok', true);
end $$;

-- La cassa dice quanti coperti ha il conto incassato di una prenotazione TheFork (0 = toglie il numero).
create or replace function public.cassa_coperti(p_chiave text, p_id text, p_coperti int) returns jsonb
language plpgsql volatile security definer set search_path = public as $$
declare pin text := public.cassa_porta_pin(p_chiave);
begin
  update public.tf_email
     set coperti_cassa = case when coalesce(p_coperti, 0) >= 1 then least(p_coperti, 200) end, tf_tentativi = 0
   where id = p_id;
  return jsonb_build_object('ok', true);
end $$;

revoke execute on function public.cassa_coperti(text, text, int) from public;
grant execute on function public.cassa_coperti(text, text, int) to anon, authenticated;


-- la tf_giorno di 52 con in più, per ogni prenotazione: 'tfSegnato' (ARRIVED, NO_SHOW…: cosa è stato scritto
-- su TheFork), 'tfErrore' (TheFork ha detto no), 'noshowAuto', 'copertiCassa'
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
                  'tfSegnato', t.tf_stato_mandato,
                  'tfErrore', case when t.tf_tentativi >= 5 then coalesce(t.tf_errore, 'errore') end,
                  'noshowAuto', t.noshow_auto,
                  'copertiCassa', t.coperti_cassa,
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
