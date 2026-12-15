-- =============================================================================
-- DASHBOARD — L'OFFERTO DAL TITOLARE (si esegue DOPO 49-pulizia-storico-orologi.sql)
-- Dalla versione 0.84.0 del gestionale (15/12/2026) un conto «offerto» è incasso in
-- contanti: lo paga il titolare. Sta GIÀ dentro cassa_sere.incasso; in più il gestionale
-- scrive in cassa_sere.dettaglio la voce "offerto" (e pagamenti.amici, lo stesso numero).
-- Nessuna delle due va sommata all'incasso: sarebbe un doppio conteggio.
-- · dash_cassa_offerto(pin, dal, al): {"sere": {"2026-12-09": 60.00, …}, "totale": 60.00}
--   solo le sere con un offerto; le altre (vecchie, cassa di prima, a mano) valgono 0.
--   L'offerto non supera mai l'incasso della sera (se l'incasso è stato corretto a mano
--   il dettaglio di prima resta, e potrebbe essere più alto).
-- Non tocca erp_incasso, dash_riepilogo, dash_cassa_articoli. Si può rieseguire.
-- =============================================================================

create or replace function public.dash_cassa_offerto(p_pin text, p_dal date, p_al date) returns jsonb
language plpgsql stable security definer set search_path = public as $$
begin
  perform public.pr_controlla_pin(p_pin);
  if p_dal is null or p_al is null or p_al < p_dal or p_al - p_dal > 400 then
    raise exception 'Periodo non valido' using hint = 'periodo';
  end if;
  return (
    select jsonb_build_object(
             'sere',   coalesce(jsonb_object_agg(t.sera, t.offerto), '{}'::jsonb),
             'totale', coalesce(sum(t.offerto), 0))
      from (select c.sera,
                   round(least(greatest((c.dettaglio->>'offerto')::numeric, 0), c.incasso), 2) as offerto
              from public.cassa_sere c
             where c.sera between p_dal and p_al
               and jsonb_typeof(c.dettaglio->'offerto') = 'number') t
     where t.offerto > 0);
end $$;
revoke execute on function public.dash_cassa_offerto(text, date, date) from public;
grant execute on function public.dash_cassa_offerto(text, date, date) to anon, authenticated;
