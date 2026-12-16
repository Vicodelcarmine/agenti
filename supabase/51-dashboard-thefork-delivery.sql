-- =============================================================================
-- DASHBOARD — THEFORK PAY E DELIVERY (si esegue DOPO 50-dashboard-offerto.sql)
-- Dal 16/12/2026 il gestionale scrive in cassa_sere.dettaglio.pagamenti anche "thefork"
-- (pagato nell'app di TheFork, gestionale 0.85.0) e "delivery" (pagato alla piattaforma
-- delle consegne, gestionale 0.86.0). Stanno GIÀ dentro l'incasso e dentro
-- pagamenti.carte: non si sommano, si fanno solo vedere.
-- · dash_cassa_offerto(pin, dal, al): come prima ("sere" e "totale" dell'offerto) e in più
--   "thefork" e "delivery": {"2026-12-16": 38.25, …}, solo le sere in cui ci sono.
--   Ogni voce non supera mai l'incasso della sera (può essere stato corretto a mano).
-- Non tocca i dati né le altre funzioni. Si può rieseguire; rieseguire il 50 la riporta
-- indietro, e allora va rieseguito anche questo.
-- =============================================================================

create or replace function public.dash_cassa_offerto(p_pin text, p_dal date, p_al date) returns jsonb
language plpgsql stable security definer set search_path = public as $$
begin
  perform public.pr_controlla_pin(p_pin);
  if p_dal is null or p_al is null or p_al < p_dal or p_al - p_dal > 400 then
    raise exception 'Periodo non valido' using hint = 'periodo';
  end if;
  return (
    with voci as (
      select c.sera, v.voce, round(least(greatest((v.valore #>> '{}')::numeric, 0), c.incasso), 2) as euro
        from public.cassa_sere c
       cross join lateral (values ('offerto',  c.dettaglio->'offerto'),
                                  ('thefork',  c.dettaglio->'pagamenti'->'thefork'),
                                  ('delivery', c.dettaglio->'pagamenti'->'delivery')) v(voce, valore)
       where c.sera between p_dal and p_al
         and jsonb_typeof(v.valore) = 'number')
    select jsonb_build_object(
             'sere',     coalesce(jsonb_object_agg(sera, euro) filter (where voce = 'offerto'  and euro > 0), '{}'::jsonb),
             'totale',   coalesce(sum(euro) filter (where voce = 'offerto'), 0),
             'thefork',  coalesce(jsonb_object_agg(sera, euro) filter (where voce = 'thefork'  and euro > 0), '{}'::jsonb),
             'delivery', coalesce(jsonb_object_agg(sera, euro) filter (where voce = 'delivery' and euro > 0), '{}'::jsonb))
      from voci);
end $$;
revoke execute on function public.dash_cassa_offerto(text, date, date) from public;
grant execute on function public.dash_cassa_offerto(text, date, date) to anon, authenticated;
