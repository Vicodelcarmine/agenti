-- =============================================================================
-- THEFORK: LE CANCELLAZIONI ARRIVANO PER EMAIL (si esegue DOPO 43-thefork-arrivi-vip.sql)
-- Dal 1/12/2026 TheFork manda al ristorante anche l'email di cancellazione. Lo script di Google
-- (MENU/collegamento-thefork) la legge e chiama tf_annulla col codice della prenotazione:
-- la prenotazione viene segnata annullata da sola e i suoi coperti si liberano.
-- Il titolare può sempre rimetterla dal cruscotto. Aggiunge una colonna, non cancella niente.
-- Si può rieseguire.
-- =============================================================================

alter table public.tf_email
  add column if not exists annullata_thefork timestamptz;   -- quando è arrivata la cancellazione di TheFork

-- p_ids: ["reservationId", ...]. Un codice che non c'è (prenotazione mai arrivata) si conta e basta.
create or replace function public.tf_annulla(p_chiave text, p_ids jsonb) returns jsonb
language plpgsql volatile security definer set search_path = public as $$
declare
  h   text;
  ids text[];
  n   int;
begin
  select chiave_hash into h from public.tf_config where id = 1;
  if h is null or coalesce(p_chiave, '') = ''
     or encode(sha256(convert_to(p_chiave, 'UTF8')), 'hex') <> h then
    raise exception 'Chiave della posta non valida' using hint = 'chiave';
  end if;
  update public.tf_config set ultimo_giro = now() where id = 1;

  select coalesce(array_agg(distinct left(trim(v), 80)), '{}') into ids
    from jsonb_array_elements_text(coalesce(p_ids, '[]'::jsonb)) v where trim(v) <> '';

  update public.tf_email
     set annullata = coalesce(annullata, now()), annullata_thefork = coalesce(annullata_thefork, now())
   where id = any(ids);
  get diagnostics n = row_count;
  return jsonb_build_object('annullate', n, 'sconosciute', coalesce(array_length(ids, 1), 0) - n);
end $$;

grant execute on function public.tf_annulla(text, jsonb) to anon, authenticated;

notify pgrst, 'reload schema';
