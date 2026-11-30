-- =============================================================================
-- THEFORK: ARRIVATI, DOPPIONI NASCOSTI, CLIENTI VIP (si esegue DOPO 42-thefork-doppioni.sql)
-- Richieste del titolare (1/12/2026):
-- · i doppioni non si devono vedere affatto (prima restavano in fondo come «annullata»);
-- · i tavoli TheFork si segnano «arrivati» o «non venuti» come le altre prenotazioni
--   (un «non venuto» libera i coperti, come per le prenotazioni del sito);
-- · un cliente si può segnare VIP: vale per il suo numero, su tutte le sue prenotazioni.
-- Aggiunge colonne e una tabella, non cancella niente. Si può rieseguire.
-- =============================================================================

alter table public.tf_email
  add column if not exists doppione     boolean not null default false,   -- sostituita da una prenotazione più recente
  add column if not exists stato_arrivo text check (stato_arrivo in ('arrivati', 'noshow'));

create table if not exists public.clienti_vip (
  telefono text primary key,                       -- col prefisso, come club_telefono()
  creato   timestamptz not null default now()
);
alter table public.clienti_vip enable row level security;

-- il doppione ora si riconosce: annullata + doppione
create or replace function public.tf_doppione() returns trigger
language plpgsql set search_path = public as $$
begin
  if new.telefono is not null and new.sera is not null then
    update public.tf_email
       set annullata = coalesce(annullata, now()), doppione = true
     where sera = new.sera and telefono = new.telefono and id <> new.id
       and not doppione and ricevuta <= new.ricevuta;
    update public.tf_email
       set annullata = coalesce(annullata, now()), doppione = true
     where id = new.id and not doppione
       and exists (select 1 from public.tf_email u
                    where u.sera = new.sera and u.telefono = new.telefono and u.id <> new.id
                      and not u.doppione and u.ricevuta > new.ricevuta);
  end if;
  return null;
end $$;

revoke execute on function public.tf_doppione() from public, anon, authenticated;

-- una volta sola: i doppioni già segnati annullati dallo script 42
update public.tf_email t
   set doppione = true, annullata = coalesce(t.annullata, now())
 where not t.doppione and t.telefono is not null and t.sera is not null
   and exists (select 1 from public.tf_email u
                where u.sera = t.sera and u.telefono = t.telefono and u.id <> t.id
                  and (u.ricevuta, u.id) > (t.ricevuta, t.id));

-- i coperti occupati di un turno: come in 41, ma un «non venuto» di TheFork non occupa più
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
      where t.sera = s and t.annullata is null and coalesce(t.stato_arrivo, '') <> 'noshow'
        and public.tf_turno(t.turno_mano) = k
        and not public.tf_doppia(t.telefono, t.sera))
  )::int
$$;

revoke execute on function public.pren_occupati_fascia(date, int) from public, anon, authenticated;


-- ================= TITOLARE (col PIN) =================

-- le prenotazioni TheFork di una sera (senza i doppioni), con arrivo e VIP;
-- 'vip' = i numeri VIP tra le prenotazioni nostre di quella sera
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
                  'arrivo', t.stato_arrivo,
                  'vip', exists (select 1 from public.clienti_vip v where v.telefono = t.telefono),
                  'doppia', public.tf_doppia(t.telefono, t.sera))
                  order by (t.annullata is not null), t.ricevuta), '[]'::jsonb)
                from public.tf_email t where t.sera = s and not t.doppione),
    'vip', (select coalesce(jsonb_agg(distinct p.telefono), '[]'::jsonb)
              from public.pren_prenotazioni p join public.clienti_vip v on v.telefono = p.telefono
             where p.sera = s),
    'prossimi', (select coalesce(jsonb_agg(jsonb_build_object('sera', x.sera, 'prenotazioni', x.n, 'persone', x.p) order by x.sera), '[]'::jsonb)
                   from (select sera, count(*) as n, sum(persone) as p from public.tf_email
                          where sera between oggi and oggi + 13 and annullata is null group by sera) x));
end $$;

-- arrivati / non venuti / niente (p_stato vuoto toglie il segno)
create or replace function public.tf_arrivo(p_pin text, p_id text, p_stato text) returns jsonb
language plpgsql volatile security definer set search_path = public as $$
declare
  n int;
begin
  perform public.pr_controlla_pin(p_pin);
  if coalesce(p_stato, '') not in ('', 'arrivati', 'noshow') then
    raise exception 'Stato non valido' using hint = 'stato';
  end if;
  update public.tf_email set stato_arrivo = nullif(p_stato, '') where id = p_id;
  get diagnostics n = row_count;
  if n = 0 then
    raise exception 'Prenotazione TheFork non trovata' using hint = 'non_trovata';
  end if;
  return jsonb_build_object('ok', true);
end $$;

-- segna o toglie il VIP a un numero di telefono
create or replace function public.vip_segna(p_pin text, p_telefono text, p_vip boolean) returns jsonb
language plpgsql volatile security definer set search_path = public as $$
declare
  tel text;
begin
  perform public.pr_controlla_pin(p_pin);
  tel := public.club_telefono(p_telefono);
  if tel is null then
    raise exception 'Manca il numero di telefono' using hint = 'telefono';
  end if;
  if coalesce(p_vip, false) then
    insert into public.clienti_vip (telefono) values (tel) on conflict (telefono) do nothing;
  else
    delete from public.clienti_vip where telefono = tel;
  end if;
  return jsonb_build_object('ok', true, 'vip', coalesce(p_vip, false));
end $$;

grant execute on function public.tf_giorno(text, text) to anon, authenticated;
grant execute on function public.tf_arrivo(text, text, text) to anon, authenticated;
grant execute on function public.vip_segna(text, text, boolean) to anon, authenticated;

notify pgrst, 'reload schema';
