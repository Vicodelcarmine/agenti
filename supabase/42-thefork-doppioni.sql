-- =============================================================================
-- THEFORK: I DOPPIONI (si esegue DOPO 41-thefork-nei-turni.sql)
-- Quando un cliente rifà la prenotazione su TheFork (stessa sera, stesso numero), TheFork manda
-- un'altra email «Nuova prenotazione» e la prima resta in elenco: il titolare vedeva due volte la
-- stessa persona (1/12/2026). Da ora vale solo l'ultima: quella di prima viene segnata annullata
-- da sola (resta in fondo, sbiadita, e si può rimettere dal cruscotto se erano davvero due tavoli).
-- Si può rieseguire.
-- =============================================================================

create or replace function public.tf_doppione() returns trigger
language plpgsql set search_path = public as $$
begin
  if new.telefono is not null and new.sera is not null then
    -- le prenotazioni più vecchie della stessa persona per la stessa sera non contano più
    update public.tf_email
       set annullata = now()
     where sera = new.sera and telefono = new.telefono and id <> new.id
       and annullata is null and ricevuta <= new.ricevuta;
    -- se questa email è arrivata in ritardo e ce n'è già una più recente, è lei il doppione
    update public.tf_email
       set annullata = now()
     where id = new.id and annullata is null
       and exists (select 1 from public.tf_email u
                    where u.sera = new.sera and u.telefono = new.telefono and u.id <> new.id
                      and u.annullata is null and u.ricevuta > new.ricevuta);
  end if;
  return null;
end $$;

revoke execute on function public.tf_doppione() from public, anon, authenticated;

drop trigger if exists tf_email_doppione on public.tf_email;
create trigger tf_email_doppione after insert on public.tf_email
  for each row execute function public.tf_doppione();

-- una volta sola: i doppioni che sono già in elenco
update public.tf_email t
   set annullata = now()
 where t.annullata is null and t.telefono is not null and t.sera is not null
   and exists (select 1 from public.tf_email u
                where u.sera = t.sera and u.telefono = t.telefono and u.id <> t.id
                  and (u.ricevuta, u.id) > (t.ricevuta, t.id));
