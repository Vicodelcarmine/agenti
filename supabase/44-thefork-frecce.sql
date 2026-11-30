-- =============================================================================
-- THEFORK: LE FRECCE ARRIVANO A TUTTE LE SERE (si esegue DOPO 43-thefork-arrivi-vip.sql)
-- Il titolare non trovava lunedì 14/12 (1/12/2026): le frecce conoscevano le sere con soli tavoli
-- TheFork solo fino a 14 giorni da oggi, e il 14 era il quindicesimo. Ora tf_giorno dice la sera
-- prima e la sera dopo con prenotazioni TheFork, senza limite di giorni.
-- È la tf_giorno di 43 con 'prima' e 'dopo' in più. Non cambia dati: si può rieseguire.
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
                          where sera between oggi and oggi + 13 and annullata is null group by sera) x),
    -- la sera prima e la sera dopo con almeno una prenotazione TheFork (anche annullata, come per le nostre)
    'prima', (select max(sera) from public.tf_email where sera < s and not doppione),
    'dopo',  (select min(sera) from public.tf_email where sera > s and not doppione));
end $$;

grant execute on function public.tf_giorno(text, text) to anon, authenticated;

notify pgrst, 'reload schema';
