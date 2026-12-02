-- =============================================================================
-- THEFORK: LE MODIFICHE ARRIVANO PER EMAIL (si esegue DOPO 46-thefork-cancellazioni.sql)
-- TheFork manda "Prenotazione modificata" quando il cliente cambia persone o data (2/12/2026).
-- Lo script di Google (MENU/collegamento-thefork) la legge e chiama tf_modifica: la prenotazione
-- prende le persone e la sera nuove, e il cruscotto mostra com'era prima.
-- L'email NON dice l'ora: un cambio di solo orario non si può leggere.
-- Aggiunge tre colonne, non cancella niente. Si può rieseguire.
-- =============================================================================

alter table public.tf_email
  add column if not exists modificata    timestamptz,   -- quando è arrivata l'ultima modifica di TheFork
  add column if not exists persone_prima int,           -- quante erano prima dell'ultima modifica
  add column if not exists sera_prima    date;          -- che sera era prima dell'ultima modifica

-- p_righe: come per tf_ricevi (id, persone, promo, sera, quando). Vale solo per le prenotazioni che ci sono
-- già: le altre si contano e basta (lo script le manda prima a tf_ricevi, che le aggiunge come nuove).
-- Una modifica più vecchia di quella già applicata si salta.
create or replace function public.tf_modifica(p_chiave text, p_righe jsonb) returns jsonb
language plpgsql volatile security definer set search_path = public as $$
declare
  h   text;
  r   jsonb;
  x   public.tf_email;
  rid text;
  sc  int;
  s   date;
  q   timestamptz;
  n   int;
  cambiate int := 0;
  uguali   int := 0;
  ignote   int := 0;
begin
  select chiave_hash into h from public.tf_config where id = 1;
  if h is null or coalesce(p_chiave, '') = ''
     or encode(sha256(convert_to(p_chiave, 'UTF8')), 'hex') <> h then
    raise exception 'Chiave della posta non valida' using hint = 'chiave';
  end if;
  update public.tf_config set ultimo_giro = now() where id = 1;

  for r in select value from jsonb_array_elements(coalesce(p_righe, '[]'::jsonb)) order by value->>'quando' loop
    rid := left(nullif(trim(coalesce(r->>'id', '')), ''), 80);
    continue when rid is null;
    select * into x from public.tf_email where id = rid;
    if x.id is null then ignote := ignote + 1; continue; end if;
    begin q := nullif(r->>'quando', '')::timestamptz; exception when others then q := null; end;
    q := coalesce(q, now());
    continue when x.modificata is not null and x.modificata >= q;

    sc := coalesce(substring(coalesce(r->>'promo', '') from '(\d{1,3})\s*%')::int, 0);
    n  := greatest(1, least(coalesce(nullif(regexp_replace(coalesce(r->>'persone', ''), '\D', '', 'g'), '')::int, x.persone), 200));
    begin s := nullif(r->>'sera', '')::date; exception when others then s := null; end;
    s := coalesce(s, x.sera);

    if n = x.persone and s is not distinct from x.sera and sc = x.sconto then
      uguali := uguali + 1;   -- è cambiato solo l'orario (o niente che l'email dica)
      update public.tf_email set modificata = q where id = rid;
      continue;
    end if;

    update public.tf_email
       set persone = n, sera = s, sconto = sc,
           promo = left(trim(coalesce(nullif(r->>'promo', ''), promo)), 200),
           persone_prima = case when n <> x.persone then x.persone else persone_prima end,
           sera_prima    = case when s is distinct from x.sera then x.sera else sera_prima end,
           -- cambiata la sera, il segno "arrivati / non venuti" non vale più
           stato_arrivo  = case when s is distinct from x.sera then null else stato_arrivo end,
           modificata = q
     where id = rid;
    cambiate := cambiate + 1;
  end loop;
  return jsonb_build_object('cambiate', cambiate, 'uguali', uguali, 'sconosciute', ignote);
end $$;

grant execute on function public.tf_modifica(text, jsonb) to anon, authenticated;


-- la tf_giorno di 44 con in più, per ogni prenotazione: 'modificata', 'personePrima', 'seraPrima'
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
                  'annullataThefork', t.annullata_thefork is not null,
                  'arrivo', t.stato_arrivo,
                  'modificata', t.modificata,
                  'personePrima', case when t.persone_prima is distinct from t.persone then t.persone_prima end,
                  'seraPrima', case when t.sera_prima is distinct from t.sera then t.sera_prima end,
                  'vip', exists (select 1 from public.clienti_vip v where v.telefono = t.telefono),
                  'doppia', public.tf_doppia(t.telefono, t.sera))
                  order by (t.annullata is not null), t.ricevuta), '[]'::jsonb)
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
