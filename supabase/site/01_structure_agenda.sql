-- =====================================================================
--  AGENDA CRF PERFECTION — INSTALLATION DANS LE PROJET DU SITE
--  Projet : crf-perfection-site (ivgxquhehuxqdxgnbmvf)
--  Tout l'agenda vit dans le schéma « agenda » : les tables du site
--  (schéma public) ne sont pas touchées.
--  À exécuter UNE fois dans SQL Editor. Ne contient aucune donnée.
-- =====================================================================

create schema if not exists agenda;
grant usage on schema agenda to anon, authenticated, service_role;

create extension if not exists pg_cron;
create extension if not exists pg_net;


-- ===================== 0001_schema.sql =====================
-- =====================================================================
--  AGENDA CRF PERFECTION — Migration 0001 : schéma de la base
--  À exécuter dans Supabase > SQL Editor (ou via la CLI Supabase),
--  AVANT 0002_rls.sql puis 0003_rappels.sql.
--  Fuseau de référence : Africa/Porto-Novo (UTC+1, sans heure d'été)
-- =====================================================================

create extension if not exists pgcrypto with schema extensions;

-- ---------------------------------------------------------------------
--  Fonction utilitaire : date du jour à Porto-Novo
-- ---------------------------------------------------------------------
create or replace function agenda.aujourdhui_porto_novo()
returns date
language sql
stable
set search_path = ''
as $$
  select (now() at time zone 'Africa/Porto-Novo')::date;
$$;

-- ---------------------------------------------------------------------
--  Table PROFILS (1 ligne par compte, liée à auth.users)
-- ---------------------------------------------------------------------
create table if not exists agenda.profils (
  id           uuid primary key references auth.users (id) on delete cascade,
  nom_complet  text not null default '',
  email        text,
  role         text not null default 'membre' check (role in ('dg', 'admin', 'membre')),
  poste        text,
  telephone    text,
  actif        boolean not null default true,
  cree_le      timestamptz not null default now(),
  modifie_le   timestamptz not null default now()
);

comment on table agenda.profils is 'Personnel de CRF Perfection (un profil par compte).';
comment on column agenda.profils.role is 'dg = Directeur Général, admin = administrateur, membre = personnel';

-- ---------------------------------------------------------------------
--  Table TACHES
-- ---------------------------------------------------------------------
create sequence if not exists agenda.taches_numero_seq;

create table if not exists agenda.taches (
  id             uuid primary key default gen_random_uuid(),
  numero         integer not null unique default nextval('agenda.taches_numero_seq'),
  intitule       text not null check (length(btrim(intitule)) > 0),
  description    text,
  date_creation  date not null default agenda.aujourdhui_porto_novo(),
  echeance       date,
  statut         text not null default 'a_faire'
                   check (statut in ('a_faire', 'en_cours', 'termine', 'bloque')),
  priorite       text not null default 'normale' check (priorite in ('normale', 'haute')),
  cree_par       uuid default auth.uid() references agenda.profils (id) on delete set null,
  date_terminee  date,
  cree_le        timestamptz not null default now(),
  modifie_le     timestamptz not null default now()
);

alter sequence agenda.taches_numero_seq owned by agenda.taches.numero;

create index if not exists taches_echeance_idx on agenda.taches (echeance);
create index if not exists taches_statut_idx   on agenda.taches (statut);
create index if not exists taches_cree_par_idx on agenda.taches (cree_par);

comment on column agenda.taches.numero is 'Numéro lisible affiché « N° 1, 2, 3… » (auto-incrémenté).';

-- ---------------------------------------------------------------------
--  Table ATTRIBUTIONS (plusieurs attributaires par tâche)
-- ---------------------------------------------------------------------
create table if not exists agenda.attributions (
  tache_id      uuid not null references agenda.taches (id) on delete cascade,
  profil_id     uuid not null references agenda.profils (id) on delete cascade,
  attribue_le   timestamptz not null default now(),
  attribue_par  uuid default auth.uid() references agenda.profils (id) on delete set null,
  primary key (tache_id, profil_id)
);

create index if not exists attributions_profil_idx on agenda.attributions (profil_id);

-- ---------------------------------------------------------------------
--  Table COMMENTAIRES
-- ---------------------------------------------------------------------
create table if not exists agenda.commentaires (
  id         uuid primary key default gen_random_uuid(),
  tache_id   uuid not null references agenda.taches (id) on delete cascade,
  auteur_id  uuid default auth.uid() references agenda.profils (id) on delete set null,
  texte      text not null check (length(btrim(texte)) > 0),
  date       timestamptz not null default now()
);

create index if not exists commentaires_tache_idx on agenda.commentaires (tache_id, date);

-- ---------------------------------------------------------------------
--  Table HISTORIQUE (trace des changements : qui, quand, avant/après)
-- ---------------------------------------------------------------------
create table if not exists agenda.historique (
  id               bigint generated always as identity primary key,
  tache_id         uuid not null references agenda.taches (id) on delete cascade,
  auteur_id        uuid references agenda.profils (id) on delete set null,
  date             timestamptz not null default now(),
  champ            text not null check (champ in ('creation', 'statut', 'echeance', 'attribution')),
  ancienne_valeur  text,
  nouvelle_valeur  text
);

create index if not exists historique_tache_idx on agenda.historique (tache_id, date);

-- =====================================================================
--  FONCTIONS D'AIDE AUX DROITS (utilisées par les politiques RLS)
--  « security definer » : elles lisent les tables sans déclencher la RLS
--  (évite les boucles infinies de politiques).
-- =====================================================================
create or replace function agenda.est_actif()
returns boolean
language sql stable security definer
set search_path = ''
as $$
  select exists (select 1 from agenda.profils p where p.id = auth.uid() and p.actif);
$$;

create or replace function agenda.est_gestionnaire()
returns boolean
language sql stable security definer
set search_path = ''
as $$
  select exists (
    select 1 from agenda.profils p
    where p.id = auth.uid() and p.actif and p.role in ('dg', 'admin')
  );
$$;

create or replace function agenda.est_dg()
returns boolean
language sql stable security definer
set search_path = ''
as $$
  select exists (
    select 1 from agenda.profils p
    where p.id = auth.uid() and p.actif and p.role = 'dg'
  );
$$;

create or replace function agenda.est_attribue(p_tache uuid)
returns boolean
language sql stable security definer
set search_path = ''
as $$
  select exists (
    select 1 from agenda.attributions a
    where a.tache_id = p_tache and a.profil_id = auth.uid()
  );
$$;

create or replace function agenda.est_createur(p_tache uuid)
returns boolean
language sql stable security definer
set search_path = ''
as $$
  select exists (
    select 1 from agenda.taches t
    where t.id = p_tache and t.cree_par = auth.uid()
  );
$$;

-- =====================================================================
--  TRIGGERS
-- =====================================================================

-- 1) Création automatique du profil lorsqu'un compte est créé / invité.
--    Le rôle est TOUJOURS « membre » à la création ; il est ensuite fixé
--    par le DG/admin (fonction admin-membres) ou en SQL pour le premier DG.
create or replace function agenda.creer_profil_nouvel_utilisateur()
returns trigger
language plpgsql security definer
set search_path = ''
as $$
begin
  -- Seuls les comptes marqués « agenda » PAR LE SERVEUR (raw_app_meta_data, que l'utilisateur
  -- ne peut pas modifier) reçoivent un profil. Les comptes du site n'en reçoivent pas.
  if coalesce(new.raw_app_meta_data ->> 'agenda', '') <> 'true' then
    return new;
  end if;
  insert into agenda.profils (id, email, nom_complet)
  values (
    new.id,
    new.email,
    coalesce(nullif(btrim(new.raw_user_meta_data ->> 'nom_complet'), ''), split_part(new.email, '@', 1))
  )
  on conflict (id) do nothing;
  return new;
end;
$$;

drop trigger if exists agenda_sur_creation_utilisateur on auth.users;
create trigger agenda_sur_creation_utilisateur
  after insert on auth.users
  for each row execute function agenda.creer_profil_nouvel_utilisateur();

-- 2) Protection des profils : seul DG/admin change rôle / activation ;
--    seul le DG nomme ou retire un DG ; on ne peut pas retirer le dernier DG actif.
create or replace function agenda.proteger_profil()
returns trigger
language plpgsql security definer
set search_path = ''
as $$
declare
  v_nb_dg integer;
begin
  new.modifie_le := now();

  -- Requêtes système (SQL Editor, clé service_role) : pas de contrôle applicatif
  if auth.uid() is null then
    return new;
  end if;

  if new.id <> old.id or new.email is distinct from old.email then
    raise exception 'Modification non autorisée de l''identifiant ou de l''email.';
  end if;

  if (new.role <> old.role or new.actif <> old.actif) then
    if not agenda.est_gestionnaire() then
      raise exception 'Seuls le DG et les administrateurs peuvent changer un rôle ou désactiver un compte.';
    end if;
    if (old.role = 'dg' or new.role = 'dg') and new.role <> old.role and not agenda.est_dg() then
      raise exception 'Seul le DG peut nommer ou retirer un DG.';
    end if;
    if new.id = auth.uid() and new.actif = false then
      raise exception 'Vous ne pouvez pas désactiver votre propre compte.';
    end if;
    if old.role = 'dg' and (new.role <> 'dg' or new.actif = false) then
      select count(*) into v_nb_dg from agenda.profils
      where role = 'dg' and actif and id <> old.id;
      if v_nb_dg = 0 then
        raise exception 'Il doit rester au moins un DG actif.';
      end if;
    end if;
  end if;

  return new;
end;
$$;

drop trigger if exists avant_maj_profil on agenda.profils;
create trigger avant_maj_profil
  before update on agenda.profils
  for each row execute function agenda.proteger_profil();

-- 3) Règles métier des tâches (avant écriture)
--    - date_terminee renseignée automatiquement
--    - un membre ne peut modifier QUE le statut d'une tâche qui lui est attribuée
--      (il peut tout modifier sur une tâche qu'il a lui-même créée, sauf N° et créateur)
create or replace function agenda.regles_tache()
returns trigger
language plpgsql security definer
set search_path = ''
as $$
begin
  new.modifie_le := now();

  if new.statut = 'termine' then
    if tg_op = 'INSERT' or old.statut <> 'termine' then
      new.date_terminee := coalesce(new.date_terminee, agenda.aujourdhui_porto_novo());
    end if;
  else
    new.date_terminee := null;
  end if;

  if auth.uid() is null or agenda.est_gestionnaire() then
    return new;
  end if;

  if tg_op = 'INSERT' then
    new.cree_par := auth.uid();
    return new;
  end if;

  -- UPDATE par un membre
  if new.numero <> old.numero or new.cree_par is distinct from old.cree_par
     or new.date_creation <> old.date_creation then
    raise exception 'Le numéro, la date de création et le créateur ne peuvent pas être modifiés.';
  end if;

  if old.cree_par is distinct from auth.uid() then
    if new.intitule is distinct from old.intitule
       or new.description is distinct from old.description
       or new.echeance is distinct from old.echeance
       or new.priorite is distinct from old.priorite then
      raise exception 'Sur une tâche qui vous est attribuée, seul le statut peut être modifié.';
    end if;
  end if;

  return new;
end;
$$;

drop trigger if exists avant_ecriture_tache on agenda.taches;
create trigger avant_ecriture_tache
  before insert or update on agenda.taches
  for each row execute function agenda.regles_tache();

-- 4) Historique automatique (création, statut, échéance)
create or replace function agenda.historiser_tache()
returns trigger
language plpgsql security definer
set search_path = ''
as $$
begin
  if tg_op = 'INSERT' then
    insert into agenda.historique (tache_id, auteur_id, champ, nouvelle_valeur)
    values (new.id, auth.uid(), 'creation', new.statut);
    return new;
  end if;

  if new.statut is distinct from old.statut then
    insert into agenda.historique (tache_id, auteur_id, champ, ancienne_valeur, nouvelle_valeur)
    values (new.id, auth.uid(), 'statut', old.statut, new.statut);
  end if;

  if new.echeance is distinct from old.echeance then
    insert into agenda.historique (tache_id, auteur_id, champ, ancienne_valeur, nouvelle_valeur)
    values (new.id, auth.uid(), 'echeance', old.echeance::text, new.echeance::text);
  end if;

  return new;
end;
$$;

drop trigger if exists apres_ecriture_tache on agenda.taches;
create trigger apres_ecriture_tache
  after insert or update on agenda.taches
  for each row execute function agenda.historiser_tache();

-- 5) Historique des attributions (ajout / retrait d'un attributaire)
create or replace function agenda.historiser_attribution()
returns trigger
language plpgsql security definer
set search_path = ''
as $$
declare
  v_nom text;
begin
  if tg_op = 'INSERT' then
    select nom_complet into v_nom from agenda.profils where id = new.profil_id;
    insert into agenda.historique (tache_id, auteur_id, champ, nouvelle_valeur)
    values (new.tache_id, auth.uid(), 'attribution', v_nom);
    return new;
  else
    -- la tâche peut être en cours de suppression (cascade) : on ignore alors
    if exists (select 1 from agenda.taches where id = old.tache_id) then
      select nom_complet into v_nom from agenda.profils where id = old.profil_id;
      insert into agenda.historique (tache_id, auteur_id, champ, ancienne_valeur)
      values (old.tache_id, auth.uid(), 'attribution', v_nom);
    end if;
    return old;
  end if;
end;
$$;

drop trigger if exists apres_ecriture_attribution on agenda.attributions;
create trigger apres_ecriture_attribution
  after insert or delete on agenda.attributions
  for each row execute function agenda.historiser_attribution();

-- 6) Numérotation : si des N° sont fournis explicitement (import),
--    la séquence est recalée pour que la prochaine tâche suive le plus grand N°.
create or replace function agenda.recaler_numerotation()
returns trigger
language plpgsql security definer
set search_path = ''
as $$
declare
  v_max integer;
  v_dernier bigint;
  v_appele boolean;
begin
  select max(numero) into v_max from agenda.taches;
  select last_value, is_called into v_dernier, v_appele from agenda.taches_numero_seq;
  if v_max is not null and (v_max > v_dernier or (v_max = v_dernier and not v_appele)) then
    perform setval('agenda.taches_numero_seq', v_max, true);
  end if;
  return null;
end;
$$;

drop trigger if exists apres_insertion_taches on agenda.taches;
create trigger apres_insertion_taches
  after insert on agenda.taches
  for each statement execute function agenda.recaler_numerotation();

-- =====================================================================
--  DROITS DE BASE (la RLS de 0002_rls.sql affine ensuite ligne par ligne)
-- =====================================================================
revoke all on agenda.profils, agenda.taches, agenda.attributions,
              agenda.commentaires, agenda.historique from anon;

grant select, update on agenda.profils to authenticated;
grant select, insert, update, delete on agenda.taches to authenticated;
grant select, insert, delete on agenda.attributions to authenticated;
grant select, insert, update, delete on agenda.commentaires to authenticated;
grant select on agenda.historique to authenticated;
grant usage, select on sequence agenda.taches_numero_seq to authenticated;

-- Rôle serveur (fonctions Edge) : les projets Supabase récents ne lui donnent plus
-- de droits automatiquement sur les nouvelles tables.
grant usage on schema public to service_role;
grant all on agenda.profils, agenda.taches, agenda.attributions,
             agenda.commentaires, agenda.historique to service_role;
grant all on sequence agenda.taches_numero_seq to service_role;
grant usage on sequence agenda.historique_id_seq to service_role;

grant execute on function agenda.est_actif(), agenda.est_gestionnaire(), agenda.est_dg(),
  agenda.est_attribue(uuid), agenda.est_createur(uuid), agenda.aujourdhui_porto_novo()
  to authenticated;

-- ===================== 0002_rls.sql =====================
-- =====================================================================
--  AGENDA CRF PERFECTION — Migration 0002 : sécurité (Row Level Security)
--
--  DG et admin : accès total (voir, créer, modifier, supprimer, assigner).
--  Membre      : voit toutes les tâches de l'équipe ;
--                modifie le statut et commente les tâches qui lui sont attribuées ;
--                crée ses propres tâches (et peut les modifier / les attribuer).
--  Compte désactivé : plus aucun accès aux données.
-- =====================================================================

alter table agenda.profils      enable row level security;
alter table agenda.taches       enable row level security;
alter table agenda.attributions enable row level security;
alter table agenda.commentaires enable row level security;
alter table agenda.historique   enable row level security;

-- ------------------------------- PROFILS -------------------------------
drop policy if exists "profils_lecture" on agenda.profils;
create policy "profils_lecture" on agenda.profils
  for select to authenticated
  using (id = auth.uid() or agenda.est_actif());

drop policy if exists "profils_modification" on agenda.profils;
create policy "profils_modification" on agenda.profils
  for update to authenticated
  using (id = auth.uid() or agenda.est_gestionnaire())
  with check (id = auth.uid() or agenda.est_gestionnaire());
-- (Le trigger proteger_profil empêche un membre de changer son rôle ou son statut actif.)
-- Pas d'INSERT/DELETE : les profils naissent avec le compte (invitation) et sont désactivés, pas supprimés.

-- ------------------------------- TACHES --------------------------------
drop policy if exists "taches_lecture" on agenda.taches;
create policy "taches_lecture" on agenda.taches
  for select to authenticated
  using (agenda.est_actif());

drop policy if exists "taches_creation" on agenda.taches;
create policy "taches_creation" on agenda.taches
  for insert to authenticated
  with check (
    agenda.est_gestionnaire()
    or (agenda.est_actif() and cree_par = auth.uid())
  );

drop policy if exists "taches_modification" on agenda.taches;
create policy "taches_modification" on agenda.taches
  for update to authenticated
  using (
    agenda.est_gestionnaire()
    or (agenda.est_actif() and (cree_par = auth.uid() or agenda.est_attribue(id)))
  )
  with check (
    agenda.est_gestionnaire()
    or (agenda.est_actif() and (cree_par = auth.uid() or agenda.est_attribue(id)))
  );
-- (Le trigger regles_tache limite un membre attributaire au seul changement de statut.)

drop policy if exists "taches_suppression" on agenda.taches;
create policy "taches_suppression" on agenda.taches
  for delete to authenticated
  using (agenda.est_gestionnaire());

-- ----------------------------- ATTRIBUTIONS ----------------------------
drop policy if exists "attributions_lecture" on agenda.attributions;
create policy "attributions_lecture" on agenda.attributions
  for select to authenticated
  using (agenda.est_actif());

drop policy if exists "attributions_ajout" on agenda.attributions;
create policy "attributions_ajout" on agenda.attributions
  for insert to authenticated
  with check (
    agenda.est_gestionnaire()
    or (agenda.est_actif() and agenda.est_createur(tache_id))
  );

drop policy if exists "attributions_retrait" on agenda.attributions;
create policy "attributions_retrait" on agenda.attributions
  for delete to authenticated
  using (
    agenda.est_gestionnaire()
    or (agenda.est_actif() and agenda.est_createur(tache_id))
  );

-- ----------------------------- COMMENTAIRES ----------------------------
drop policy if exists "commentaires_lecture" on agenda.commentaires;
create policy "commentaires_lecture" on agenda.commentaires
  for select to authenticated
  using (agenda.est_actif());

drop policy if exists "commentaires_ajout" on agenda.commentaires;
create policy "commentaires_ajout" on agenda.commentaires
  for insert to authenticated
  with check (
    auteur_id = auth.uid()
    and (
      agenda.est_gestionnaire()
      or (agenda.est_actif() and (agenda.est_attribue(tache_id) or agenda.est_createur(tache_id)))
    )
  );

drop policy if exists "commentaires_modification" on agenda.commentaires;
create policy "commentaires_modification" on agenda.commentaires
  for update to authenticated
  using (auteur_id = auth.uid() and agenda.est_actif())
  with check (auteur_id = auth.uid());

drop policy if exists "commentaires_suppression" on agenda.commentaires;
create policy "commentaires_suppression" on agenda.commentaires
  for delete to authenticated
  using ((auteur_id = auth.uid() and agenda.est_actif()) or agenda.est_gestionnaire());

-- ------------------------------ HISTORIQUE -----------------------------
-- Lecture seule : l'historique est écrit uniquement par les triggers.
drop policy if exists "historique_lecture" on agenda.historique;
create policy "historique_lecture" on agenda.historique
  for select to authenticated
  using (agenda.est_actif());

-- ===================== 0003_rappels.sql =====================
-- =====================================================================
--  AGENDA CRF PERFECTION — Migration 0003 : architecture des RAPPELS
--  (notifications « échéance dans 48 h » et « tâche échue »)
--
--  ⚠ PRÉPARÉ MAIS NON ACTIVÉ : aucune notification n'est envoyée tant que
--    la planification (pg_cron, en bas de fichier) n'est pas activée et que
--    la fonction Edge « rappels-echeances » n'a pas RAPPELS_ACTIFS=true.
-- =====================================================================

-- Préférences de chaque membre
create table if not exists agenda.preferences_rappels (
  profil_id     uuid primary key references agenda.profils (id) on delete cascade,
  echeance_48h  boolean not null default true,
  tache_echue   boolean not null default true,
  canal         text not null default 'push' check (canal in ('push', 'email', 'aucun')),
  modifie_le    timestamptz not null default now()
);

-- Abonnements « Web Push » (un par appareil / navigateur)
create table if not exists agenda.abonnements_push (
  id          uuid primary key default gen_random_uuid(),
  profil_id   uuid not null default auth.uid() references agenda.profils (id) on delete cascade,
  endpoint    text not null unique,
  p256dh      text not null,
  auth        text not null,
  appareil    text,
  cree_le     timestamptz not null default now()
);

-- Journal des rappels envoyés (évite les doublons)
create table if not exists agenda.journal_rappels (
  id         bigint generated always as identity primary key,
  tache_id   uuid not null references agenda.taches (id) on delete cascade,
  profil_id  uuid not null references agenda.profils (id) on delete cascade,
  type       text not null check (type in ('echeance_48h', 'echue')),
  envoye_le  timestamptz not null default now(),
  unique (tache_id, profil_id, type)
);

alter table agenda.preferences_rappels enable row level security;
alter table agenda.abonnements_push    enable row level security;
alter table agenda.journal_rappels     enable row level security;

revoke all on agenda.preferences_rappels, agenda.abonnements_push, agenda.journal_rappels from anon;
grant select, insert, update on agenda.preferences_rappels to authenticated;
grant select, insert, delete on agenda.abonnements_push to authenticated;
grant select on agenda.journal_rappels to authenticated;

drop policy if exists "prefs_les_miennes" on agenda.preferences_rappels;
create policy "prefs_les_miennes" on agenda.preferences_rappels
  for all to authenticated
  using (profil_id = auth.uid()) with check (profil_id = auth.uid());

drop policy if exists "push_les_miens" on agenda.abonnements_push;
create policy "push_les_miens" on agenda.abonnements_push
  for all to authenticated
  using (profil_id = auth.uid()) with check (profil_id = auth.uid());

drop policy if exists "journal_les_miens" on agenda.journal_rappels;
create policy "journal_les_miens" on agenda.journal_rappels
  for select to authenticated
  using (profil_id = auth.uid() or agenda.est_gestionnaire());

-- Liste des rappels à envoyer maintenant (utilisée par la fonction Edge)
create or replace function agenda.rappels_a_envoyer()
returns table (
  tache_id uuid, numero integer, intitule text, echeance date,
  profil_id uuid, nom_complet text, type text
)
language sql stable security definer
set search_path = ''
as $$
  with candidats as (
    select t.id as tache_id, t.numero, t.intitule, t.echeance, a.profil_id,
           case
             when t.echeance < agenda.aujourdhui_porto_novo() then 'echue'
             else 'echeance_48h'
           end as type
    from agenda.taches t
    join agenda.attributions a on a.tache_id = t.id
    join agenda.profils p on p.id = a.profil_id and p.actif
    where t.statut <> 'termine'
      and t.echeance is not null
      and t.echeance <= agenda.aujourdhui_porto_novo() + 2
  )
  select c.tache_id, c.numero, c.intitule, c.echeance, c.profil_id, p.nom_complet, c.type
  from candidats c
  join agenda.profils p on p.id = c.profil_id
  left join agenda.preferences_rappels pr on pr.profil_id = c.profil_id
  where not exists (
          select 1 from agenda.journal_rappels j
          where j.tache_id = c.tache_id and j.profil_id = c.profil_id and j.type = c.type
        )
    and coalesce(pr.canal, 'push') <> 'aucun'
    and (
      (c.type = 'echue' and coalesce(pr.tache_echue, true))
      or (c.type = 'echeance_48h' and coalesce(pr.echeance_48h, true))
    );
$$;

revoke execute on function agenda.rappels_a_envoyer() from public, anon, authenticated;
grant execute on function agenda.rappels_a_envoyer() to service_role;
grant all on agenda.preferences_rappels, agenda.abonnements_push, agenda.journal_rappels to service_role;

-- ---------------------------------------------------------------------
--  ACTIVATION FUTURE (laisser commenté pour l'instant)
--  1) Database > Extensions : activer « pg_cron » et « pg_net »
--  2) Déployer la fonction Edge : supabase functions deploy rappels-echeances
--  3) Décommenter et adapter (URL du projet + clé service_role stockée dans Vault)
-- ---------------------------------------------------------------------
-- select cron.schedule(
--   'rappels-echeances-quotidiens',
--   '0 7 * * *',   -- tous les jours à 07:00 UTC = 08:00 à Porto-Novo
--   $$
--   select net.http_post(
--     url     := 'https://VOTRE-PROJET.supabase.co/functions/v1/rappels-echeances',
--     headers := jsonb_build_object(
--       'Content-Type', 'application/json',
--       'Authorization', 'Bearer ' || (select decrypted_secret from vault.decrypted_secrets where name = 'service_role_key')
--     ),
--     body    := '{}'::jsonb
--   );
--   $$
-- );

-- ===================== 0004_admin.sql =====================
-- =====================================================================
--  AGENDA CRF PERFECTION — Migration 0004 : page Administration
--  État des comptes (invitation acceptée, dernière connexion),
--  réservé au DG et aux administrateurs.
--  À exécuter dans Supabase > SQL Editor (après 0001 à 0003).
-- =====================================================================

create or replace function agenda.admin_comptes()
returns table (
  id                  uuid,
  email               text,
  invite_le           timestamptz,
  compte_active       boolean,
  derniere_connexion  timestamptz
)
language plpgsql stable security definer
set search_path = ''
as $$
begin
  if not agenda.est_gestionnaire() then
    raise exception 'Réservé au DG et aux administrateurs.';
  end if;
  return query
    select u.id,
           u.email::text,
           coalesce(u.invited_at, u.created_at),
           (u.email_confirmed_at is not null and u.last_sign_in_at is not null),
           u.last_sign_in_at
    from auth.users u
    join agenda.profils p on p.id = u.id;
end;
$$;

revoke execute on function agenda.admin_comptes() from public, anon;
grant execute on function agenda.admin_comptes() to authenticated;

-- ===================== 0005_roles.sql =====================
-- =====================================================================
--  AGENDA CRF PERFECTION — Migration 0005 : séparation des rôles
--
--  admin  : administration de l'agenda (comptes, rôles, invitations,
--           état des comptes) + tous les droits sur les tâches
--  dg     : tous les droits sur les tâches (créer, attribuer, modifier,
--           supprimer), PAS d'accès à l'administration des comptes
--  membre : inchangé
-- =====================================================================

-- Fonction d'aide : l'utilisateur connecté est-il administrateur actif ?
create or replace function agenda.est_admin()
returns boolean
language sql stable security definer
set search_path = ''
as $$
  select exists (
    select 1 from agenda.profils p
    where p.id = auth.uid() and p.actif and p.role = 'admin'
  );
$$;
grant execute on function agenda.est_admin() to authenticated, service_role;

-- Profils : chacun modifie le sien ; seul l'admin modifie ceux des autres
drop policy if exists "profils_modification" on agenda.profils;
create policy "profils_modification" on agenda.profils
  for update to authenticated
  using (id = auth.uid() or agenda.est_admin())
  with check (id = auth.uid() or agenda.est_admin());

-- Rôles et activation : réservés à l'administrateur
create or replace function agenda.proteger_profil()
returns trigger
language plpgsql security definer
set search_path = ''
as $$
declare
  v_nb_admin integer;
begin
  new.modifie_le := now();

  -- Requêtes système (SQL Editor, fonctions Edge) : pas de contrôle applicatif
  if auth.uid() is null then
    return new;
  end if;

  if new.id <> old.id or new.email is distinct from old.email then
    raise exception 'Modification non autorisée de l''identifiant ou de l''email.';
  end if;

  if (new.role <> old.role or new.actif <> old.actif) then
    if not agenda.est_admin() then
      raise exception 'Seul l''administrateur peut changer un rôle ou désactiver un compte.';
    end if;
    if new.id = auth.uid() then
      raise exception 'Vous ne pouvez pas modifier votre propre rôle ni désactiver votre compte.';
    end if;
  end if;

  -- Il doit toujours rester au moins un administrateur actif
  if old.role = 'admin' and old.actif and (new.role <> 'admin' or new.actif = false) then
    select count(*) into v_nb_admin from agenda.profils
    where role = 'admin' and actif and id <> old.id;
    if v_nb_admin = 0 then
      raise exception 'Il doit rester au moins un administrateur actif.';
    end if;
  end if;

  return new;
end;
$$;

-- État des comptes : réservé à l'administrateur
create or replace function agenda.admin_comptes()
returns table (id uuid, email text, invite_le timestamptz, compte_active boolean, derniere_connexion timestamptz)
language plpgsql stable security definer
set search_path = ''
as $$
begin
  if not agenda.est_admin() then
    raise exception 'Réservé à l''administrateur.';
  end if;
  return query
    select u.id, u.email::text, coalesce(u.invited_at, u.created_at),
           (u.email_confirmed_at is not null and u.last_sign_in_at is not null),
           u.last_sign_in_at
    from auth.users u
    join agenda.profils p on p.id = u.id;
end;
$$;
revoke execute on function agenda.admin_comptes() from public, anon;
grant execute on function agenda.admin_comptes() to authenticated;

comment on column agenda.profils.role is 'admin = administrateur de l''agenda, dg = Directeur Général (tous droits sur les tâches), membre = personnel';

-- ===================== 0006_visibilite_notifications.sql =====================
-- =====================================================================
--  AGENDA CRF PERFECTION — Migration 0006
--  1) Visibilité : DG et administrateur voient toutes les tâches ;
--     un membre ne voit que SES tâches (attribuées à lui ou créées par lui)
--  2) Notifications dans l'application quand quelqu'un vous confie une tâche
-- =====================================================================

-- ---------------------------- 1) VISIBILITÉ ----------------------------
drop policy if exists "taches_lecture" on agenda.taches;
create policy "taches_lecture" on agenda.taches
  for select to authenticated
  using (
    agenda.est_gestionnaire()
    or (agenda.est_actif() and (cree_par = auth.uid() or agenda.est_attribue(id)))
  );

drop policy if exists "attributions_lecture" on agenda.attributions;
create policy "attributions_lecture" on agenda.attributions
  for select to authenticated
  using (
    agenda.est_gestionnaire()
    or (agenda.est_actif() and (profil_id = auth.uid() or agenda.est_attribue(tache_id) or agenda.est_createur(tache_id)))
  );

drop policy if exists "commentaires_lecture" on agenda.commentaires;
create policy "commentaires_lecture" on agenda.commentaires
  for select to authenticated
  using (
    agenda.est_gestionnaire()
    or (agenda.est_actif() and (agenda.est_attribue(tache_id) or agenda.est_createur(tache_id)))
  );

drop policy if exists "historique_lecture" on agenda.historique;
create policy "historique_lecture" on agenda.historique
  for select to authenticated
  using (
    agenda.est_gestionnaire()
    or (agenda.est_actif() and (agenda.est_attribue(tache_id) or agenda.est_createur(tache_id)))
  );

-- -------------------------- 2) NOTIFICATIONS ---------------------------
create table if not exists agenda.notifications (
  id         bigint generated always as identity primary key,
  profil_id  uuid not null references agenda.profils (id) on delete cascade,
  tache_id   uuid references agenda.taches (id) on delete cascade,
  type       text not null default 'attribution' check (type in ('attribution')),
  auteur_id  uuid references agenda.profils (id) on delete set null,
  lu         boolean not null default false,
  cree_le    timestamptz not null default now()
);
create index if not exists notifications_profil_idx on agenda.notifications (profil_id, lu, cree_le desc);

alter table agenda.notifications enable row level security;
revoke all on agenda.notifications from anon;
grant select, update, delete on agenda.notifications to authenticated;
grant all on agenda.notifications to service_role;

drop policy if exists "notifications_les_miennes" on agenda.notifications;
create policy "notifications_les_miennes" on agenda.notifications
  for select to authenticated using (profil_id = auth.uid());
drop policy if exists "notifications_marquer_lu" on agenda.notifications;
create policy "notifications_marquer_lu" on agenda.notifications
  for update to authenticated using (profil_id = auth.uid()) with check (profil_id = auth.uid());
drop policy if exists "notifications_effacer" on agenda.notifications;
create policy "notifications_effacer" on agenda.notifications
  for delete to authenticated using (profil_id = auth.uid());

-- Une notification est créée quand QUELQU'UN D'AUTRE vous attribue une tâche
create or replace function agenda.notifier_attribution()
returns trigger
language plpgsql security definer
set search_path = ''
as $$
begin
  if new.attribue_par is not null and new.attribue_par <> new.profil_id then
    insert into agenda.notifications (profil_id, tache_id, type, auteur_id)
    values (new.profil_id, new.tache_id, 'attribution', new.attribue_par);
  end if;
  return new;
end;
$$;

drop trigger if exists apres_attribution_notifier on agenda.attributions;
create trigger apres_attribution_notifier
  after insert on agenda.attributions
  for each row execute function agenda.notifier_attribution();

-- ===================== 0007_ameliorations.sql =====================
-- =====================================================================
--  AGENDA CRF PERFECTION — Migration 0007 : améliorations
--
--   1. Notifications étendues : statut (terminée / bloquée), commentaires,
--      rappels (48 h, échue), demandes de report et réponses
--   2. Demandes de report d'échéance (membre → DG / admin)
--   3. Projets (catégories de tâches)
--   4. Étapes (checklist) dans une tâche
--   5. Pièces jointes (stockage Supabase, dossier privé)
--   6. Tâches récurrentes (chaque semaine / chaque mois)
--   7. Rappels automatiques et journal des envois (récap, sauvegarde)
--
--  À exécuter dans Supabase > SQL Editor, après 0001 à 0006.
-- =====================================================================

-- ---------------------------------------------------------------------
--  Fonction d'aide : l'utilisateur peut-il voir / contribuer à la tâche ?
--  (DG, admin, attributaire ou créateur)
-- ---------------------------------------------------------------------
create or replace function agenda.peut_voir_tache(p_tache uuid)
returns boolean
language sql stable security definer
set search_path = ''
as $$
  select agenda.est_gestionnaire()
      or (agenda.est_actif() and (agenda.est_attribue(p_tache) or agenda.est_createur(p_tache)));
$$;

-- Variante tolérante pour les chemins de fichiers (« <uuid>/<nom> »)
create or replace function agenda.peut_voir_tache_texte(p_tache text)
returns boolean
language plpgsql stable security definer
set search_path = ''
as $$
begin
  return agenda.peut_voir_tache(p_tache::uuid);
exception when others then
  return false;
end;
$$;
grant execute on function agenda.peut_voir_tache(uuid), agenda.peut_voir_tache_texte(text) to authenticated, service_role;

-- =====================================================================
--  1. NOTIFICATIONS ÉTENDUES
-- =====================================================================
alter table agenda.notifications add column if not exists details jsonb;
alter table agenda.notifications drop constraint if exists notifications_type_check;
alter table agenda.notifications add constraint notifications_type_check
  check (type in ('attribution', 'statut', 'commentaire', 'rappel_48h', 'rappel_echue', 'report_demande', 'report_reponse'));

-- Destinataires « direction » : DG actifs
create or replace function agenda.ids_dg_actifs()
returns setof uuid
language sql stable security definer
set search_path = ''
as $$
  select id from agenda.profils where role = 'dg' and actif;
$$;

-- a) Tâche terminée ou bloquée → le DG et le créateur sont prévenus
create or replace function agenda.notifier_statut()
returns trigger
language plpgsql security definer
set search_path = ''
as $$
begin
  if auth.uid() is null or new.statut is not distinct from old.statut
     or new.statut not in ('termine', 'bloque') then
    return new;
  end if;
  insert into agenda.notifications (profil_id, tache_id, type, auteur_id, details)
  select distinct d.id, new.id, 'statut', auth.uid(), jsonb_build_object('statut', new.statut)
  from (
    select agenda.ids_dg_actifs() as id
    union
    select p.id from agenda.profils p where p.id = new.cree_par and p.actif
  ) d
  where d.id is not null and d.id <> auth.uid();
  return new;
end;
$$;

drop trigger if exists apres_statut_notifier on agenda.taches;
create trigger apres_statut_notifier
  after update of statut on agenda.taches
  for each row execute function agenda.notifier_statut();

-- b) Nouveau commentaire → attributaires et créateur prévenus (sauf l'auteur)
create or replace function agenda.notifier_commentaire()
returns trigger
language plpgsql security definer
set search_path = ''
as $$
begin
  insert into agenda.notifications (profil_id, tache_id, type, auteur_id, details)
  select distinct d.id, new.tache_id, 'commentaire', new.auteur_id, jsonb_build_object('extrait', left(new.texte, 160))
  from (
    select a.profil_id as id from agenda.attributions a where a.tache_id = new.tache_id
    union
    select t.cree_par from agenda.taches t where t.id = new.tache_id
  ) d
  join agenda.profils p on p.id = d.id and p.actif
  where d.id is distinct from new.auteur_id;
  return new;
end;
$$;

drop trigger if exists apres_commentaire_notifier on agenda.commentaires;
create trigger apres_commentaire_notifier
  after insert on agenda.commentaires
  for each row execute function agenda.notifier_commentaire();

-- =====================================================================
--  2. DEMANDES DE REPORT D'ÉCHÉANCE
-- =====================================================================
create table if not exists agenda.demandes_report (
  id                 bigint generated always as identity primary key,
  tache_id           uuid not null references agenda.taches (id) on delete cascade,
  demandeur_id       uuid not null default auth.uid() references agenda.profils (id) on delete cascade,
  ancienne_echeance  date,
  nouvelle_echeance  date not null,
  motif              text not null check (length(btrim(motif)) > 0),
  statut             text not null default 'en_attente' check (statut in ('en_attente', 'acceptee', 'refusee')),
  reponse            text,
  traite_par         uuid references agenda.profils (id) on delete set null,
  traite_le          timestamptz,
  cree_le            timestamptz not null default now()
);
create unique index if not exists demandes_report_une_en_attente
  on agenda.demandes_report (tache_id, demandeur_id) where statut = 'en_attente';

alter table agenda.demandes_report enable row level security;
revoke all on agenda.demandes_report from anon;
grant select, insert on agenda.demandes_report to authenticated;
grant all on agenda.demandes_report to service_role;

drop policy if exists "reports_lecture" on agenda.demandes_report;
create policy "reports_lecture" on agenda.demandes_report
  for select to authenticated
  using (demandeur_id = auth.uid() or agenda.peut_voir_tache(tache_id));

drop policy if exists "reports_demande" on agenda.demandes_report;
create policy "reports_demande" on agenda.demandes_report
  for insert to authenticated
  with check (
    demandeur_id = auth.uid() and agenda.est_actif()
    and (agenda.est_attribue(tache_id) or agenda.est_createur(tache_id))
  );

-- Valeurs imposées à la création + notification au DG
create or replace function agenda.preparer_report()
returns trigger
language plpgsql security definer
set search_path = ''
as $$
begin
  new.statut := 'en_attente';
  new.traite_par := null;
  new.traite_le := null;
  new.reponse := null;
  select echeance into new.ancienne_echeance from agenda.taches where id = new.tache_id;
  return new;
end;
$$;
drop trigger if exists avant_report on agenda.demandes_report;
create trigger avant_report before insert on agenda.demandes_report
  for each row execute function agenda.preparer_report();

create or replace function agenda.notifier_report()
returns trigger
language plpgsql security definer
set search_path = ''
as $$
begin
  insert into agenda.notifications (profil_id, tache_id, type, auteur_id, details)
  select d, new.tache_id, 'report_demande', new.demandeur_id,
         jsonb_build_object('demande_id', new.id, 'nouvelle_echeance', new.nouvelle_echeance, 'motif', left(new.motif, 160))
  from agenda.ids_dg_actifs() d
  where d <> new.demandeur_id;
  return new;
end;
$$;
drop trigger if exists apres_report on agenda.demandes_report;
create trigger apres_report after insert on agenda.demandes_report
  for each row execute function agenda.notifier_report();

-- Accepter / refuser (DG ou admin) : met à jour l'échéance si acceptée, prévient le demandeur
create or replace function agenda.traiter_report(p_id bigint, p_accepter boolean, p_reponse text default null)
returns void
language plpgsql security definer
set search_path = ''
as $$
declare
  d agenda.demandes_report;
begin
  if not agenda.est_gestionnaire() then
    raise exception 'Réservé au DG et à l''administrateur.';
  end if;
  select * into d from agenda.demandes_report where id = p_id for update;
  if d.id is null then raise exception 'Demande introuvable.'; end if;
  if d.statut <> 'en_attente' then raise exception 'Cette demande a déjà été traitée.'; end if;

  update agenda.demandes_report
     set statut = case when p_accepter then 'acceptee' else 'refusee' end,
         reponse = nullif(btrim(coalesce(p_reponse, '')), ''),
         traite_par = auth.uid(), traite_le = now()
   where id = p_id;

  if p_accepter then
    update agenda.taches set echeance = d.nouvelle_echeance where id = d.tache_id;
  end if;

  insert into agenda.notifications (profil_id, tache_id, type, auteur_id, details)
  values (d.demandeur_id, d.tache_id, 'report_reponse', auth.uid(),
          jsonb_build_object('acceptee', p_accepter, 'nouvelle_echeance', d.nouvelle_echeance,
                             'reponse', nullif(btrim(coalesce(p_reponse, '')), '')));
end;
$$;
revoke execute on function agenda.traiter_report(bigint, boolean, text) from public, anon;
grant execute on function agenda.traiter_report(bigint, boolean, text) to authenticated;

-- =====================================================================
--  3. PROJETS
-- =====================================================================
create table if not exists agenda.projets (
  id       uuid primary key default gen_random_uuid(),
  nom      text not null unique check (length(btrim(nom)) > 0),
  couleur  text not null default '#1B2A41',
  archive  boolean not null default false,
  cree_le  timestamptz not null default now()
);
alter table agenda.projets enable row level security;
revoke all on agenda.projets from anon;
grant select, insert, update, delete on agenda.projets to authenticated;
grant all on agenda.projets to service_role;

drop policy if exists "projets_lecture" on agenda.projets;
create policy "projets_lecture" on agenda.projets for select to authenticated using (agenda.est_actif());
drop policy if exists "projets_gestion" on agenda.projets;
create policy "projets_gestion" on agenda.projets for all to authenticated
  using (agenda.est_gestionnaire()) with check (agenda.est_gestionnaire());

alter table agenda.taches add column if not exists projet_id uuid references agenda.projets (id) on delete set null;
create index if not exists taches_projet_idx on agenda.taches (projet_id);

-- =====================================================================
--  4. ÉTAPES (CHECKLIST)
-- =====================================================================
create table if not exists agenda.etapes (
  id        uuid primary key default gen_random_uuid(),
  tache_id  uuid not null references agenda.taches (id) on delete cascade,
  texte     text not null check (length(btrim(texte)) > 0),
  fait      boolean not null default false,
  ordre     integer not null default 0,
  cree_le   timestamptz not null default now()
);
create index if not exists etapes_tache_idx on agenda.etapes (tache_id, ordre);
alter table agenda.etapes enable row level security;
revoke all on agenda.etapes from anon;
grant select, insert, update, delete on agenda.etapes to authenticated;
grant all on agenda.etapes to service_role;

drop policy if exists "etapes_lecture" on agenda.etapes;
create policy "etapes_lecture" on agenda.etapes for select to authenticated using (agenda.peut_voir_tache(tache_id));
drop policy if exists "etapes_cocher" on agenda.etapes;
create policy "etapes_cocher" on agenda.etapes for update to authenticated
  using (agenda.peut_voir_tache(tache_id)) with check (agenda.peut_voir_tache(tache_id));
drop policy if exists "etapes_ajout" on agenda.etapes;
create policy "etapes_ajout" on agenda.etapes for insert to authenticated
  with check (agenda.est_gestionnaire() or (agenda.est_actif() and agenda.est_createur(tache_id)));
drop policy if exists "etapes_suppression" on agenda.etapes;
create policy "etapes_suppression" on agenda.etapes for delete to authenticated
  using (agenda.est_gestionnaire() or (agenda.est_actif() and agenda.est_createur(tache_id)));

-- =====================================================================
--  5. PIÈCES JOINTES (bucket privé « pieces-jointes », 10 Mo max)
--     Chemin des fichiers : <id de la tâche>/<horodatage>-<nom>
-- =====================================================================
insert into storage.buckets (id, name, public, file_size_limit)
values ('pieces-jointes', 'pieces-jointes', false, 10485760)
on conflict (id) do nothing;

create table if not exists agenda.pieces_jointes (
  id          uuid primary key default gen_random_uuid(),
  tache_id    uuid not null references agenda.taches (id) on delete cascade,
  nom         text not null,
  chemin      text not null unique,
  taille      bigint,
  type_mime   text,
  ajoute_par  uuid default auth.uid() references agenda.profils (id) on delete set null,
  cree_le     timestamptz not null default now()
);
create index if not exists pieces_jointes_tache_idx on agenda.pieces_jointes (tache_id);
alter table agenda.pieces_jointes enable row level security;
revoke all on agenda.pieces_jointes from anon;
grant select, insert, delete on agenda.pieces_jointes to authenticated;
grant all on agenda.pieces_jointes to service_role;

drop policy if exists "pj_lecture" on agenda.pieces_jointes;
create policy "pj_lecture" on agenda.pieces_jointes for select to authenticated using (agenda.peut_voir_tache(tache_id));
drop policy if exists "pj_ajout" on agenda.pieces_jointes;
create policy "pj_ajout" on agenda.pieces_jointes for insert to authenticated
  with check (ajoute_par = auth.uid() and agenda.peut_voir_tache(tache_id));
drop policy if exists "pj_suppression" on agenda.pieces_jointes;
create policy "pj_suppression" on agenda.pieces_jointes for delete to authenticated
  using (ajoute_par = auth.uid() or agenda.est_gestionnaire());

-- Droits sur les fichiers eux-mêmes
drop policy if exists "agenda_pj_fichiers_lecture" on storage.objects;
create policy "agenda_pj_fichiers_lecture" on storage.objects for select to authenticated
  using (bucket_id = 'pieces-jointes' and agenda.peut_voir_tache_texte((storage.foldername(name))[1]));
drop policy if exists "agenda_pj_fichiers_ajout" on storage.objects;
create policy "agenda_pj_fichiers_ajout" on storage.objects for insert to authenticated
  with check (bucket_id = 'pieces-jointes' and agenda.peut_voir_tache_texte((storage.foldername(name))[1]));
drop policy if exists "agenda_pj_fichiers_suppression" on storage.objects;
create policy "agenda_pj_fichiers_suppression" on storage.objects for delete to authenticated
  using (
    bucket_id = 'pieces-jointes'
    and (agenda.est_gestionnaire()
         or exists (select 1 from agenda.pieces_jointes pj where pj.chemin = name and pj.ajoute_par = auth.uid()))
  );

-- =====================================================================
--  6. TÂCHES RÉCURRENTES
-- =====================================================================
alter table agenda.taches add column if not exists recurrence text not null default 'aucune';
alter table agenda.taches drop constraint if exists taches_recurrence_check;
alter table agenda.taches add constraint taches_recurrence_check check (recurrence in ('aucune', 'hebdomadaire', 'mensuelle'));
alter table agenda.taches add column if not exists recurrence_suivante uuid references agenda.taches (id) on delete set null;

-- Règles métier : un membre non créateur ne peut pas non plus changer le projet ni la récurrence ;
-- les créations automatiques (récurrence) gardent le créateur d'origine.
create or replace function agenda.regles_tache()
returns trigger
language plpgsql security definer
set search_path = ''
as $$
begin
  new.modifie_le := now();

  if new.statut = 'termine' then
    if tg_op = 'INSERT' or old.statut <> 'termine' then
      new.date_terminee := coalesce(new.date_terminee, agenda.aujourdhui_porto_novo());
    end if;
  else
    new.date_terminee := null;
  end if;

  if auth.uid() is null or agenda.est_gestionnaire()
     or current_setting('agenda.creation_systeme', true) = 'oui' then
    return new;
  end if;

  if tg_op = 'INSERT' then
    new.cree_par := auth.uid();
    return new;
  end if;

  if new.numero <> old.numero or new.cree_par is distinct from old.cree_par
     or new.date_creation <> old.date_creation then
    raise exception 'Le numéro, la date de création et le créateur ne peuvent pas être modifiés.';
  end if;

  if old.cree_par is distinct from auth.uid() then
    if new.intitule is distinct from old.intitule
       or new.description is distinct from old.description
       or new.echeance is distinct from old.echeance
       or new.priorite is distinct from old.priorite
       or new.projet_id is distinct from old.projet_id
       or new.recurrence is distinct from old.recurrence then
      raise exception 'Sur une tâche qui vous est attribuée, seul le statut peut être modifié.';
    end if;
  end if;

  return new;
end;
$$;

-- Quand une tâche récurrente est terminée, la suivante est créée automatiquement
create or replace function agenda.creer_occurrence_suivante()
returns trigger
language plpgsql security definer
set search_path = ''
as $$
declare
  v_id uuid;
  v_echeance date;
begin
  if new.statut <> 'termine' or old.statut = 'termine' or new.recurrence = 'aucune'
     or new.recurrence_suivante is not null then
    return new;
  end if;

  v_echeance := coalesce(new.echeance, agenda.aujourdhui_porto_novo());
  v_echeance := case new.recurrence
                  when 'hebdomadaire' then v_echeance + 7
                  else (v_echeance + interval '1 month')::date
                end;

  perform set_config('agenda.creation_systeme', 'oui', true);

  insert into agenda.taches (intitule, description, echeance, priorite, projet_id, recurrence, cree_par)
  values (new.intitule, new.description, v_echeance, new.priorite, new.projet_id, new.recurrence, new.cree_par)
  returning id into v_id;

  insert into agenda.attributions (tache_id, profil_id, attribue_par)
  select v_id, a.profil_id, a.attribue_par
  from agenda.attributions a
  join agenda.profils p on p.id = a.profil_id and p.actif
  where a.tache_id = new.id;

  insert into agenda.etapes (tache_id, texte, ordre)
  select v_id, e.texte, e.ordre from agenda.etapes e where e.tache_id = new.id;

  update agenda.taches set recurrence_suivante = v_id where id = new.id;

  perform set_config('agenda.creation_systeme', '', true);
  return new;
end;
$$;

drop trigger if exists apres_terminee_recurrence on agenda.taches;
create trigger apres_terminee_recurrence
  after update of statut on agenda.taches
  for each row execute function agenda.creer_occurrence_suivante();

-- =====================================================================
--  7. RAPPELS AUTOMATIQUES (appelés chaque jour par la fonction Edge)
-- =====================================================================
alter table agenda.journal_rappels drop constraint if exists journal_rappels_type_check;
alter table agenda.journal_rappels add constraint journal_rappels_type_check check (type in ('echeance_48h', 'echue'));

-- Génère les rappels du jour (notifications dans l'application + journal)
-- et renvoie la liste pour l'envoi des emails. Un rappel n'est jamais envoyé deux fois.
create or replace function agenda.generer_rappels()
returns table (profil_id uuid, email text, nom_complet text, tache_id uuid, numero integer,
               intitule text, echeance date, type text)
language plpgsql security definer
set search_path = ''
as $$
#variable_conflict use_column
begin
  return query
  with dus as (
    select * from agenda.rappels_a_envoyer()
  ), journal as (
    insert into agenda.journal_rappels (tache_id, profil_id, type)
    select d.tache_id, d.profil_id, d.type from dus d
    on conflict do nothing
    returning journal_rappels.tache_id, journal_rappels.profil_id, journal_rappels.type
  ), notifs as (
    insert into agenda.notifications (profil_id, tache_id, type, details)
    select j.profil_id, j.tache_id,
           case when j.type = 'echue' then 'rappel_echue' else 'rappel_48h' end,
           null
    from journal j
    returning 1
  )
  select j.profil_id, p.email, p.nom_complet, t.id, t.numero, t.intitule, t.echeance, j.type
  from journal j
  join agenda.profils p on p.id = j.profil_id
  join agenda.taches t on t.id = j.tache_id
  order by p.email, t.echeance;
end;
$$;
revoke execute on function agenda.generer_rappels() from public, anon, authenticated;
grant execute on function agenda.generer_rappels() to service_role;

-- Journal des envois périodiques (récapitulatif du lundi, sauvegarde)
create table if not exists agenda.journal_envois (
  cle        text primary key,
  envoye_le  timestamptz not null default now()
);
alter table agenda.journal_envois enable row level security;
revoke all on agenda.journal_envois from anon, authenticated;
grant all on agenda.journal_envois to service_role;

-- Droits du rôle serveur sur les nouvelles fonctions
grant execute on function agenda.ids_dg_actifs() to service_role;

-- ===================== 0008_planification.sql =====================
-- =====================================================================
--  AGENDA CRF PERFECTION — Migration 0008 : planification quotidienne
--  Chaque jour à 07:00 UTC (08:00 à Porto-Novo), appel de la fonction
--  « rappels-echeances » : rappels 48 h / tâches échues, et le lundi
--  récapitulatif pour le DG + sauvegarde pour l'administration.
--
--  Prérequis : fonction Edge « rappels-echeances » déployée
--  avec « Verify JWT » DÉSACTIVÉ (elle n'envoie jamais deux fois la même chose).
-- =====================================================================

-- (re)programmation idempotente
select cron.unschedule(jobid) from cron.job where jobname = 'agenda-rappels-quotidiens';

select cron.schedule(
  'agenda-rappels-quotidiens',
  '0 7 * * *',
  $$
  select net.http_post(
    url := 'https://ivgxquhehuxqdxgnbmvf.supabase.co/functions/v1/rappels-echeances',
    headers := '{"Content-Type": "application/json"}'::jsonb,
    body := '{}'::jsonb,
    timeout_milliseconds := 60000
  );
  $$
);


-- ===================== 0009_emails_accuses.sql =====================
-- =====================================================================
--  AGENDA CRF PERFECTION — Migration 0009
--   1. Toutes les notifications partent aussi PAR EMAIL
--      (fonction Edge « envoyer-notifications », déclenchée à chaque
--       nouvelle notification + vérification toutes les 10 minutes)
--   2. ACCUSÉ DE RÉCEPTION : l'attributaire confirme avoir bien reçu
--      une tâche ; la personne qui la lui a confiée est prévenue.
--
--  À exécuter après 0001 à 0008, puis déployer « envoyer-notifications »
--  (Verify JWT désactivé).
-- =====================================================================

-- ------------------------------------------------------------------
--  1. Suivi de l'envoi des emails
-- ------------------------------------------------------------------
alter table agenda.notifications add column if not exists email_envoye_le timestamptz;
alter table agenda.notifications add column if not exists email_tentatives integer not null default 0;

-- Les notifications déjà existantes ne sont pas envoyées après coup
update agenda.notifications set email_envoye_le = coalesce(email_envoye_le, now()) where email_envoye_le is null;

create index if not exists notifications_email_a_envoyer_idx
  on agenda.notifications (id) where email_envoye_le is null;

alter table agenda.notifications drop constraint if exists notifications_type_check;
alter table agenda.notifications add constraint notifications_type_check
  check (type in ('attribution', 'statut', 'commentaire', 'rappel_48h', 'rappel_echue',
                  'report_demande', 'report_reponse', 'accuse_reception'));

-- Les rappels du matin ont leur propre email groupé : leurs notifications sont marquées « envoyées »
create or replace function agenda.generer_rappels()
returns table (profil_id uuid, email text, nom_complet text, tache_id uuid, numero integer,
               intitule text, echeance date, type text)
language plpgsql security definer
set search_path = ''
as $$
#variable_conflict use_column
begin
  return query
  with dus as (
    select * from agenda.rappels_a_envoyer()
  ), journal as (
    insert into agenda.journal_rappels (tache_id, profil_id, type)
    select d.tache_id, d.profil_id, d.type from dus d
    on conflict do nothing
    returning journal_rappels.tache_id, journal_rappels.profil_id, journal_rappels.type
  ), notifs as (
    insert into agenda.notifications (profil_id, tache_id, type, details, email_envoye_le)
    select j.profil_id, j.tache_id,
           case when j.type = 'echue' then 'rappel_echue' else 'rappel_48h' end,
           null, now()
    from journal j
    returning 1
  )
  select j.profil_id, p.email, p.nom_complet, t.id, t.numero, t.intitule, t.echeance, j.type
  from journal j
  join agenda.profils p on p.id = j.profil_id
  join agenda.taches t on t.id = j.tache_id
  order by p.email, t.echeance;
end;
$$;
revoke execute on function agenda.generer_rappels() from public, anon, authenticated;
grant execute on function agenda.generer_rappels() to service_role;

-- Réserve un lot de notifications à envoyer par email (sans doublon, même en parallèle)
create or replace function agenda.reserver_notifications_email(p_limite integer default 40)
returns table (
  id bigint, type text, details jsonb, cree_le timestamptz,
  destinataire_email text, destinataire_nom text, auteur_nom text,
  tache_id uuid, numero integer, intitule text, description text, echeance date, priorite text,
  co_attributaires text
)
language plpgsql security definer
set search_path = ''
as $$
#variable_conflict use_column
begin
  return query
  with choisies as (
    select n.id from agenda.notifications n
    where n.email_envoye_le is null and n.email_tentatives < 3
      and n.cree_le > now() - interval '2 days'
    order by n.id
    limit p_limite
    for update skip locked
  ), reservees as (
    update agenda.notifications n
       set email_envoye_le = now(), email_tentatives = n.email_tentatives + 1
      from choisies c
     where n.id = c.id
    returning n.id, n.type, n.details, n.cree_le, n.profil_id, n.auteur_id, n.tache_id
  )
  select r.id, r.type, r.details, r.cree_le,
         d.email, d.nom_complet, a.nom_complet,
         t.id, t.numero, t.intitule, t.description, t.echeance, t.priorite,
         (select string_agg(p.nom_complet, ', ' order by p.nom_complet)
            from agenda.attributions x join agenda.profils p on p.id = x.profil_id
           where x.tache_id = t.id and x.profil_id <> r.profil_id)
  from reservees r
  join agenda.profils d on d.id = r.profil_id and d.actif
  left join agenda.profils a on a.id = r.auteur_id
  left join agenda.taches t on t.id = r.tache_id
  order by r.id;
end;
$$;
revoke execute on function agenda.reserver_notifications_email(integer) from public, anon, authenticated;
grant execute on function agenda.reserver_notifications_email(integer) to service_role;

-- Déclenche l'envoi dès qu'une notification est créée (appel HTTP asynchrone, pg_net).
-- En cas d'indisponibilité, la vérification toutes les 10 minutes prend le relais.
create or replace function agenda.declencher_envoi_emails()
returns trigger
language plpgsql security definer
set search_path = ''
as $$
begin
  begin
    perform net.http_post(
      url := 'https://ivgxquhehuxqdxgnbmvf.supabase.co/functions/v1/envoyer-notifications',
      headers := '{"Content-Type": "application/json"}'::jsonb,
      body := '{}'::jsonb,
      timeout_milliseconds := 30000
    );
  exception when others then
    null; -- ne bloque jamais la création de la notification
  end;
  return null;
end;
$$;

drop trigger if exists apres_notification_email on agenda.notifications;
create trigger apres_notification_email
  after insert on agenda.notifications
  for each statement execute function agenda.declencher_envoi_emails();

-- Filet de sécurité : toutes les 10 minutes
do $$
begin
  perform cron.unschedule(jobid) from cron.job where jobname = 'agenda-emails-notifications';
  perform cron.schedule(
    'agenda-emails-notifications',
    '*/10 * * * *',
    $c$ select net.http_post(
          url := 'https://ivgxquhehuxqdxgnbmvf.supabase.co/functions/v1/envoyer-notifications',
          headers := '{"Content-Type": "application/json"}'::jsonb,
          body := '{}'::jsonb,
          timeout_milliseconds := 60000) $c$
  );
exception when others then
  raise notice 'pg_cron indisponible : exécutez d''abord 0008_planification.sql';
end;
$$;

-- ------------------------------------------------------------------
--  2. Accusé de réception
-- ------------------------------------------------------------------
alter table agenda.attributions add column if not exists recu_le timestamptz;

-- Les tâches qu'on s'est attribuées soi-même sont « reçues » d'office
update agenda.attributions set recu_le = attribue_le
 where recu_le is null and attribue_par = profil_id;

create or replace function agenda.attribution_auto_recue()
returns trigger
language plpgsql
set search_path = ''
as $$
begin
  if new.attribue_par is not null and new.attribue_par = new.profil_id then
    new.recu_le := coalesce(new.recu_le, now());
  end if;
  return new;
end;
$$;
drop trigger if exists avant_attribution_recue on agenda.attributions;
create trigger avant_attribution_recue
  before insert on agenda.attributions
  for each row execute function agenda.attribution_auto_recue();

-- L'attributaire confirme ; la personne qui a confié la tâche est prévenue
create or replace function agenda.confirmer_reception(p_tache uuid)
returns timestamptz
language plpgsql security definer
set search_path = ''
as $$
declare
  v_par uuid;
  v_le timestamptz;
begin
  if not agenda.est_actif() then
    raise exception 'Compte inactif.';
  end if;
  update agenda.attributions
     set recu_le = now()
   where tache_id = p_tache and profil_id = auth.uid() and recu_le is null
  returning attribue_par, recu_le into v_par, v_le;

  if v_le is null then
    select recu_le into v_le from agenda.attributions where tache_id = p_tache and profil_id = auth.uid();
    if v_le is null then
      raise exception 'Cette tâche ne vous est pas attribuée.';
    end if;
    return v_le; -- déjà confirmée
  end if;

  if v_par is not null and v_par <> auth.uid() then
    insert into agenda.notifications (profil_id, tache_id, type, auteur_id)
    select v_par, p_tache, 'accuse_reception', auth.uid()
    where exists (select 1 from agenda.profils where id = v_par and actif);
  end if;
  return v_le;
end;
$$;
revoke execute on function agenda.confirmer_reception(uuid) from public, anon;
grant execute on function agenda.confirmer_reception(uuid) to authenticated;

-- ===================== 0010_chat_photos_cloture.sql =====================
-- =====================================================================
--  AGENDA CRF PERFECTION — Migration 0010
--   1. CHAT : discussion « Général » (toute l'équipe) + conversations privées
--   2. PHOTO DE PROFIL (stockage « avatars »)
--   3. CLÔTURE / BLOCAGE : le compte rendu ou le motif accompagne la
--      notification (et l'email) envoyée au DG
--  À exécuter après 0001 à 0009.
-- =====================================================================

-- =====================================================================
--  1. CHAT
-- =====================================================================
create table if not exists agenda.conversations (
  id                  uuid primary key default gen_random_uuid(),
  type                text not null check (type in ('general', 'directe')),
  cle                 text not null unique,           -- 'general' ou '<uuid>:<uuid>' (ordre croissant)
  cree_le             timestamptz not null default now(),
  dernier_message_le  timestamptz
);

create table if not exists agenda.participants (
  conversation_id  uuid not null references agenda.conversations (id) on delete cascade,
  profil_id        uuid not null references agenda.profils (id) on delete cascade,
  primary key (conversation_id, profil_id)
);
create index if not exists participants_profil_idx on agenda.participants (profil_id);

create table if not exists agenda.messages (
  id               bigint generated always as identity primary key,
  conversation_id  uuid not null references agenda.conversations (id) on delete cascade,
  auteur_id        uuid default auth.uid() references agenda.profils (id) on delete set null,
  texte            text not null check (length(btrim(texte)) between 1 and 4000),
  cree_le          timestamptz not null default now()
);
create index if not exists messages_conversation_idx on agenda.messages (conversation_id, cree_le);

create table if not exists agenda.lectures (
  conversation_id  uuid not null references agenda.conversations (id) on delete cascade,
  profil_id        uuid not null references agenda.profils (id) on delete cascade,
  lu_le            timestamptz not null default now(),
  primary key (conversation_id, profil_id)
);

insert into agenda.conversations (type, cle) values ('general', 'general') on conflict (cle) do nothing;

-- L'utilisateur connecté fait-il partie de la conversation ?
create or replace function agenda.est_membre_conversation(p_conversation uuid)
returns boolean
language sql stable security definer
set search_path = ''
as $$
  select agenda.est_actif() and (
    exists (select 1 from agenda.conversations c where c.id = p_conversation and c.type = 'general')
    or exists (select 1 from agenda.participants p where p.conversation_id = p_conversation and p.profil_id = auth.uid())
  );
$$;
grant execute on function agenda.est_membre_conversation(uuid) to authenticated, service_role;

alter table agenda.conversations enable row level security;
alter table agenda.participants  enable row level security;
alter table agenda.messages      enable row level security;
alter table agenda.lectures      enable row level security;
revoke all on agenda.conversations, agenda.participants, agenda.messages, agenda.lectures from anon;
grant select on agenda.conversations, agenda.participants to authenticated;
grant select, insert, delete on agenda.messages to authenticated;
grant select, insert, update on agenda.lectures to authenticated;
grant all on agenda.conversations, agenda.participants, agenda.messages, agenda.lectures to service_role;

drop policy if exists "conv_lecture" on agenda.conversations;
create policy "conv_lecture" on agenda.conversations for select to authenticated using (agenda.est_membre_conversation(id));
drop policy if exists "participants_lecture" on agenda.participants;
create policy "participants_lecture" on agenda.participants for select to authenticated using (agenda.est_membre_conversation(conversation_id));
drop policy if exists "messages_lecture" on agenda.messages;
create policy "messages_lecture" on agenda.messages for select to authenticated using (agenda.est_membre_conversation(conversation_id));
drop policy if exists "messages_envoi" on agenda.messages;
create policy "messages_envoi" on agenda.messages for insert to authenticated
  with check (auteur_id = auth.uid() and agenda.est_membre_conversation(conversation_id));
drop policy if exists "messages_suppression" on agenda.messages;
create policy "messages_suppression" on agenda.messages for delete to authenticated using (auteur_id = auth.uid());
drop policy if exists "lectures_les_miennes" on agenda.lectures;
create policy "lectures_les_miennes" on agenda.lectures for all to authenticated
  using (profil_id = auth.uid()) with check (profil_id = auth.uid());

-- Date du dernier message (tri de la liste)
create or replace function agenda.maj_dernier_message()
returns trigger
language plpgsql security definer
set search_path = ''
as $$
begin
  update agenda.conversations set dernier_message_le = new.cree_le where id = new.conversation_id;
  return new;
end;
$$;
drop trigger if exists apres_message on agenda.messages;
create trigger apres_message after insert on agenda.messages
  for each row execute function agenda.maj_dernier_message();

-- Ouvre (ou crée) la conversation privée avec une autre personne
create or replace function agenda.ouvrir_conversation(p_autre uuid)
returns uuid
language plpgsql security definer
set search_path = ''
as $$
declare
  v_cle text;
  v_id uuid;
begin
  if not agenda.est_actif() then raise exception 'Compte inactif.'; end if;
  if p_autre = auth.uid() then raise exception 'Choisissez une autre personne.'; end if;
  if not exists (select 1 from agenda.profils where id = p_autre and actif) then
    raise exception 'Cette personne n''a pas de compte actif.';
  end if;
  v_cle := least(auth.uid()::text, p_autre::text) || ':' || greatest(auth.uid()::text, p_autre::text);
  insert into agenda.conversations (type, cle) values ('directe', v_cle) on conflict (cle) do nothing;
  select id into v_id from agenda.conversations where cle = v_cle;
  insert into agenda.participants (conversation_id, profil_id)
  values (v_id, auth.uid()), (v_id, p_autre) on conflict do nothing;
  return v_id;
end;
$$;
revoke execute on function agenda.ouvrir_conversation(uuid) from public, anon;
grant execute on function agenda.ouvrir_conversation(uuid) to authenticated;

-- Liste des conversations de l'utilisateur avec dernier message et non-lus
create or replace function agenda.resume_conversations()
returns table (id uuid, type text, autre_id uuid, dernier_texte text, dernier_auteur uuid,
               dernier_le timestamptz, non_lus integer)
language sql stable security definer
set search_path = ''
as $$
  select c.id, c.type,
         (select p.profil_id from agenda.participants p where p.conversation_id = c.id and p.profil_id <> auth.uid() limit 1),
         m.texte, m.auteur_id, m.cree_le,
         (select count(*)::int from agenda.messages x
           where x.conversation_id = c.id
             and x.auteur_id is distinct from auth.uid()
             and x.cree_le > greatest(coalesce(l.lu_le, '-infinity'::timestamptz),
                                      (select pr.cree_le from agenda.profils pr where pr.id = auth.uid())))
  from agenda.conversations c
  left join agenda.lectures l on l.conversation_id = c.id and l.profil_id = auth.uid()
  left join lateral (
    select texte, auteur_id, cree_le from agenda.messages mm
    where mm.conversation_id = c.id order by mm.cree_le desc limit 1
  ) m on true
  where agenda.est_membre_conversation(c.id)
  order by (c.type = 'general') desc, c.dernier_message_le desc nulls last;
$$;
revoke execute on function agenda.resume_conversations() from public, anon;
grant execute on function agenda.resume_conversations() to authenticated;

create or replace function agenda.marquer_conversation_lue(p_conversation uuid)
returns void
language sql security definer
set search_path = ''
as $$
  insert into agenda.lectures (conversation_id, profil_id, lu_le)
  select p_conversation, auth.uid(), now()
  where agenda.est_membre_conversation(p_conversation)
  on conflict (conversation_id, profil_id) do update set lu_le = excluded.lu_le;
$$;
revoke execute on function agenda.marquer_conversation_lue(uuid) from public, anon;
grant execute on function agenda.marquer_conversation_lue(uuid) to authenticated;

-- Messages en direct (Supabase Realtime ; la sécurité ci-dessus s'applique)
do $$
begin
  alter publication supabase_realtime add table agenda.messages;
exception when others then
  raise notice 'Realtime : %', sqlerrm;
end;
$$;

-- =====================================================================
--  2. PHOTO DE PROFIL
--     Fichiers : avatars/<id du profil>/<horodatage>.jpg (bucket public, 1 Mo max)
-- =====================================================================
alter table agenda.profils add column if not exists photo_url text;

insert into storage.buckets (id, name, public, file_size_limit)
values ('avatars', 'avatars', true, 1048576)
on conflict (id) do nothing;

drop policy if exists "agenda_avatars_ajout" on storage.objects;
create policy "agenda_avatars_ajout" on storage.objects for insert to authenticated
  with check (bucket_id = 'avatars' and (storage.foldername(name))[1] = auth.uid()::text);
drop policy if exists "agenda_avatars_modif" on storage.objects;
create policy "agenda_avatars_modif" on storage.objects for update to authenticated
  using (bucket_id = 'avatars' and (storage.foldername(name))[1] = auth.uid()::text);
drop policy if exists "agenda_avatars_suppression" on storage.objects;
create policy "agenda_avatars_suppression" on storage.objects for delete to authenticated
  using (bucket_id = 'avatars' and (storage.foldername(name))[1] = auth.uid()::text);

-- =====================================================================
--  3. COMPTE RENDU DE CLÔTURE / MOTIF DE BLOCAGE
--     L'application enregistre le commentaire « ✅ Terminée : … » ou « 🚫 Bloquée : … »
--     juste AVANT de changer le statut ; il est repris dans la notification.
-- =====================================================================
create or replace function agenda.notifier_statut()
returns trigger
language plpgsql security definer
set search_path = ''
as $$
declare
  v_note text;
begin
  if auth.uid() is null or new.statut is not distinct from old.statut
     or new.statut not in ('termine', 'bloque') then
    return new;
  end if;
  select left(c.texte, 400) into v_note
  from agenda.commentaires c
  where c.tache_id = new.id and c.auteur_id = auth.uid()
    and c.date > now() - interval '10 minutes'
    and (c.texte like '✅%' or c.texte like '🚫%')
  order by c.date desc limit 1;

  insert into agenda.notifications (profil_id, tache_id, type, auteur_id, details)
  select distinct d.id, new.id, 'statut', auth.uid(), jsonb_build_object('statut', new.statut, 'note', v_note)
  from (
    select agenda.ids_dg_actifs() as id
    union
    select p.id from agenda.profils p where p.id = new.cree_par and p.actif
    union
    -- la personne qui a confié la tâche est aussi prévenue
    select a.attribue_par from agenda.attributions a
    join agenda.profils p on p.id = a.attribue_par and p.actif
    where a.tache_id = new.id
  ) d
  where d.id is not null and d.id <> auth.uid();
  return new;
end;
$$;

-- Ces commentaires automatiques ne génèrent pas, en plus, une notification « commentaire »
create or replace function agenda.notifier_commentaire()
returns trigger
language plpgsql security definer
set search_path = ''
as $$
begin
  if new.texte like '✅ Terminée%' or new.texte like '🚫 Bloquée%' then
    return new;
  end if;
  insert into agenda.notifications (profil_id, tache_id, type, auteur_id, details)
  select distinct d.id, new.tache_id, 'commentaire', new.auteur_id, jsonb_build_object('extrait', left(new.texte, 160))
  from (
    select a.profil_id as id from agenda.attributions a where a.tache_id = new.tache_id
    union
    select t.cree_par from agenda.taches t where t.id = new.tache_id
  ) d
  join agenda.profils p on p.id = d.id and p.actif
  where d.id is distinct from new.auteur_id;
  return new;
end;
$$;

-- ===================== 0011_correctif_stockage.sql =====================
-- =====================================================================
--  AGENDA CRF PERFECTION — Migration 0011 : correctif du stockage
--  - Photos de profil : droit de relecture (nécessaire à l'enregistrement)
--  - Espaces « avatars » et « pieces-jointes » visibles des utilisateurs connectés
-- =====================================================================

-- Relire les photos (bucket public) : nécessaire pour enregistrer un fichier
drop policy if exists "agenda_avatars_lecture" on storage.objects;
create policy "agenda_avatars_lecture" on storage.objects for select to authenticated
  using (bucket_id = 'avatars');

-- Voir les deux espaces de stockage de l'agenda (évite « Bucket not found »)
drop policy if exists "agenda_buckets_lecture" on storage.buckets;
create policy "agenda_buckets_lecture" on storage.buckets for select to authenticated
  using (id in ('avatars', 'pieces-jointes'));


-- ===================== 0012_reunions.sql =====================
-- =====================================================================
--  AGENDA CRF PERFECTION — Migration 0012 : RÉUNIONS ET ÉVÉNEMENTS
--   - Planification (réunion, projet, événement) avec lien Meet / Zoom
--   - Répétition hebdomadaire (ex. réunion du staff mardi et vendredi à 19 h)
--   - Notification (cloche + email) aux participants à la création / modification
--   - Rappel 30 minutes avant (cloche + email), vérifié toutes les 5 minutes
--  À exécuter après 0001 à 0011. Heures en Africa/Porto-Novo.
-- =====================================================================

create table if not exists agenda.evenements (
  id               uuid primary key default gen_random_uuid(),
  titre            text not null check (length(btrim(titre)) > 0),
  description      text,
  type             text not null default 'reunion' check (type in ('reunion', 'projet', 'evenement')),
  debut            timestamptz not null,               -- première occurrence (date + heure)
  duree_minutes    integer not null default 60 check (duree_minutes between 5 and 1440),
  lien             text,                               -- lien Google Meet, Zoom, Teams…
  lieu             text,
  recurrence       text not null default 'aucune' check (recurrence in ('aucune', 'hebdomadaire')),
  jours_semaine    integer[] not null default '{}',     -- 1 = lundi … 7 = dimanche
  fin_recurrence   date,
  pour_tous        boolean not null default true,
  annule           boolean not null default false,
  cree_par         uuid default auth.uid() references agenda.profils (id) on delete set null,
  cree_le          timestamptz not null default now(),
  modifie_le       timestamptz not null default now(),
  check (recurrence = 'aucune' or cardinality(jours_semaine) > 0)
);

create table if not exists agenda.evenement_participants (
  evenement_id  uuid not null references agenda.evenements (id) on delete cascade,
  profil_id     uuid not null references agenda.profils (id) on delete cascade,
  primary key (evenement_id, profil_id)
);

create table if not exists agenda.journal_rappels_reunions (
  evenement_id  uuid not null references agenda.evenements (id) on delete cascade,
  occurrence    timestamptz not null,
  profil_id     uuid not null references agenda.profils (id) on delete cascade,
  envoye_le     timestamptz not null default now(),
  primary key (evenement_id, occurrence, profil_id)
);

-- L'utilisateur est-il concerné par l'événement ?
create or replace function agenda.concerne_evenement(p_evenement uuid)
returns boolean
language sql stable security definer
set search_path = ''
as $$
  select agenda.est_actif() and exists (
    select 1 from agenda.evenements e
    where e.id = p_evenement
      and (e.pour_tous or e.cree_par = auth.uid() or agenda.est_gestionnaire()
           or exists (select 1 from agenda.evenement_participants p where p.evenement_id = e.id and p.profil_id = auth.uid()))
  );
$$;
grant execute on function agenda.concerne_evenement(uuid) to authenticated, service_role;

-- Destinataires d'un événement (profils actifs)
create or replace function agenda.destinataires_evenement(p_evenement uuid)
returns setof uuid
language sql stable security definer
set search_path = ''
as $$
  select p.id from agenda.profils p
  join agenda.evenements e on e.id = p_evenement
  where p.actif
    and (e.pour_tous
         or p.id = e.cree_par
         or exists (select 1 from agenda.evenement_participants x where x.evenement_id = e.id and x.profil_id = p.id));
$$;

alter table agenda.evenements enable row level security;
alter table agenda.evenement_participants enable row level security;
alter table agenda.journal_rappels_reunions enable row level security;
revoke all on agenda.evenements, agenda.evenement_participants, agenda.journal_rappels_reunions from anon;
grant select, insert, update, delete on agenda.evenements, agenda.evenement_participants to authenticated;
grant all on agenda.evenements, agenda.evenement_participants, agenda.journal_rappels_reunions to service_role;

drop policy if exists "evenements_lecture" on agenda.evenements;
create policy "evenements_lecture" on agenda.evenements for select to authenticated using (agenda.concerne_evenement(id));
drop policy if exists "evenements_gestion" on agenda.evenements;
create policy "evenements_gestion" on agenda.evenements for all to authenticated
  using (agenda.est_gestionnaire()) with check (agenda.est_gestionnaire());
drop policy if exists "ev_participants_lecture" on agenda.evenement_participants;
create policy "ev_participants_lecture" on agenda.evenement_participants for select to authenticated
  using (agenda.concerne_evenement(evenement_id));
drop policy if exists "ev_participants_gestion" on agenda.evenement_participants;
create policy "ev_participants_gestion" on agenda.evenement_participants for all to authenticated
  using (agenda.est_gestionnaire()) with check (agenda.est_gestionnaire());

-- ---------------------------------------------------------------------
--  Occurrences entre deux instants (réunions ponctuelles et répétées)
--  (respecte la sécurité : chacun ne voit que ses événements)
-- ---------------------------------------------------------------------
create or replace function agenda.occurrences_evenements(p_de timestamptz, p_a timestamptz)
returns table (evenement_id uuid, debut timestamptz, fin timestamptz)
language sql stable
set search_path = ''
as $$
  select e.id, e.debut, e.debut + make_interval(mins => e.duree_minutes)
  from agenda.evenements e
  where not e.annule and e.recurrence = 'aucune'
    and e.debut < p_a and e.debut + make_interval(mins => e.duree_minutes) > p_de
  union all
  select e.id, o.debut, o.debut + make_interval(mins => e.duree_minutes)
  from agenda.evenements e
  cross join lateral (
    select ((j::date + (e.debut at time zone 'Africa/Porto-Novo')::time) at time zone 'Africa/Porto-Novo') as debut
    from generate_series(
      greatest((e.debut at time zone 'Africa/Porto-Novo')::date, (p_de at time zone 'Africa/Porto-Novo')::date - 1)::timestamp,
      least(coalesce(e.fin_recurrence, date '9999-12-31'), (p_a at time zone 'Africa/Porto-Novo')::date + 1)::timestamp,
      interval '1 day'
    ) j
    where extract(isodow from j)::int = any (e.jours_semaine)
  ) o
  where not e.annule and e.recurrence = 'hebdomadaire'
    and o.debut >= e.debut - interval '1 minute'
    and o.debut < p_a and o.debut + make_interval(mins => e.duree_minutes) > p_de
  order by 2;
$$;
grant execute on function agenda.occurrences_evenements(timestamptz, timestamptz) to authenticated, service_role;

-- ---------------------------------------------------------------------
--  Notifications
-- ---------------------------------------------------------------------
alter table agenda.notifications drop constraint if exists notifications_type_check;
alter table agenda.notifications add constraint notifications_type_check
  check (type in ('attribution', 'statut', 'commentaire', 'rappel_48h', 'rappel_echue',
                  'report_demande', 'report_reponse', 'accuse_reception', 'reunion', 'rappel_reunion'));

-- Prochaine occurrence d'un événement (pour le texte des notifications)
create or replace function agenda.prochaine_occurrence(p_evenement uuid)
returns timestamptz
language sql stable security definer
set search_path = ''
as $$
  select o.debut from agenda.occurrences_evenements(now() - interval '1 hour', now() + interval '60 days') o
  where o.evenement_id = p_evenement order by o.debut limit 1;
$$;

-- Création / modification / annulation → tous les participants sont prévenus
create or replace function agenda.notifier_evenement()
returns trigger
language plpgsql security definer
set search_path = ''
as $$
declare
  v_etat text;
begin
  if tg_op = 'INSERT' then
    v_etat := 'nouveau';
  elsif new.annule and not old.annule then
    v_etat := 'annule';
  elsif new.debut is distinct from old.debut or new.lien is distinct from old.lien
        or new.jours_semaine is distinct from old.jours_semaine or new.recurrence is distinct from old.recurrence
        or new.titre is distinct from old.titre or new.lieu is distinct from old.lieu then
    v_etat := 'modifie';
  else
    return new;
  end if;

  insert into agenda.notifications (profil_id, type, auteur_id, details)
  select d, 'reunion', new.cree_par,
         jsonb_build_object(
           'evenement_id', new.id, 'etat', v_etat, 'titre', new.titre, 'type_evenement', new.type,
           'debut', coalesce(agenda.prochaine_occurrence(new.id), new.debut),
           'duree', new.duree_minutes, 'lien', new.lien, 'lieu', new.lieu,
           'recurrence', new.recurrence, 'jours', to_jsonb(new.jours_semaine), 'description', left(new.description, 500))
  from agenda.destinataires_evenement(new.id) d
  where d is distinct from coalesce(auth.uid(), new.cree_par);
  return new;
end;
$$;

drop trigger if exists apres_evenement_notifier on agenda.evenements;
create trigger apres_evenement_notifier
  after insert or update on agenda.evenements
  for each row execute function agenda.notifier_evenement();

-- Participants choisis ajoutés APRÈS la création : on les prévient aussi
create or replace function agenda.notifier_participant()
returns trigger
language plpgsql security definer
set search_path = ''
as $$
declare
  e agenda.evenements;
begin
  select * into e from agenda.evenements where id = new.evenement_id;
  if e.pour_tous or new.profil_id = e.cree_par then return new; end if;
  insert into agenda.notifications (profil_id, type, auteur_id, details)
  select new.profil_id, 'reunion', e.cree_par,
         jsonb_build_object('evenement_id', e.id, 'etat', 'nouveau', 'titre', e.titre, 'type_evenement', e.type,
           'debut', coalesce(agenda.prochaine_occurrence(e.id), e.debut), 'duree', e.duree_minutes,
           'lien', e.lien, 'lieu', e.lieu, 'recurrence', e.recurrence, 'jours', to_jsonb(e.jours_semaine),
           'description', left(e.description, 500))
  where exists (select 1 from agenda.profils where id = new.profil_id and actif);
  return new;
end;
$$;
drop trigger if exists apres_participant_notifier on agenda.evenement_participants;
create trigger apres_participant_notifier
  after insert on agenda.evenement_participants
  for each row execute function agenda.notifier_participant();

-- ---------------------------------------------------------------------
--  Rappel 30 minutes avant (appelé toutes les 5 minutes)
-- ---------------------------------------------------------------------
create or replace function agenda.generer_rappels_reunions()
returns integer
language plpgsql security definer
set search_path = ''
as $$
declare
  n integer;
begin
  with prochaines as (
    select o.evenement_id, o.debut
    from agenda.occurrences_evenements(now(), now() + interval '31 minutes') o
    where o.debut > now()
  ), cibles as (
    select p.evenement_id, p.debut, d as profil_id
    from prochaines p
    cross join lateral agenda.destinataires_evenement(p.evenement_id) d
  ), journal as (
    insert into agenda.journal_rappels_reunions (evenement_id, occurrence, profil_id)
    select evenement_id, debut, profil_id from cibles
    on conflict do nothing
    returning evenement_id, occurrence, profil_id
  ), notifs as (
    insert into agenda.notifications (profil_id, type, details)
    select j.profil_id, 'rappel_reunion',
           jsonb_build_object('evenement_id', e.id, 'titre', e.titre, 'type_evenement', e.type, 'debut', j.occurrence,
                              'duree', e.duree_minutes, 'lien', e.lien, 'lieu', e.lieu)
    from journal j join agenda.evenements e on e.id = j.evenement_id
    returning 1
  )
  select count(*) into n from notifs;
  return n;
end;
$$;
revoke execute on function agenda.generer_rappels_reunions() from public, anon, authenticated;
grant execute on function agenda.generer_rappels_reunions() to service_role;

-- Planification toutes les 5 minutes (les emails partent ensuite via envoyer-notifications)
do $$
begin
  perform cron.unschedule(jobid) from cron.job where jobname = 'agenda-rappels-reunions';
  perform cron.schedule('agenda-rappels-reunions', '*/5 * * * *', 'select agenda.generer_rappels_reunions()');
exception when others then
  raise notice 'pg_cron indisponible : exécutez d''abord 0008_planification.sql';
end;
$$;

-- ===================== 0013_lien_reunion.sql =====================
-- =====================================================================
--  AGENDA CRF PERFECTION — Migration 0013
--  Lien de réunion : on ne garde que l'adresse (https://…), même si du texte
--  a été collé avec. S'applique aux enregistrements futurs ; corrige aussi
--  les réunions existantes SANS renvoyer de notification.
-- =====================================================================
create or replace function agenda.nettoyer_lien_reunion()
returns trigger
language plpgsql
set search_path = ''
as $$
begin
  if new.lien is not null then
    new.lien := nullif(rtrim(substring(new.lien from 'https?://[^[:space:]<>"'']+'), '.,;:)]'), '');
  end if;
  return new;
end;
$$;
drop trigger if exists avant_evenement_lien on agenda.evenements;
create trigger avant_evenement_lien
  before insert or update of lien on agenda.evenements
  for each row execute function agenda.nettoyer_lien_reunion();

-- Correction des réunions déjà enregistrées, sans notification (trigger désactivé le temps de la mise à jour)
alter table agenda.evenements disable trigger apres_evenement_notifier;
update agenda.evenements
   set lien = nullif(rtrim(substring(lien from 'https?://[^[:space:]<>"'']+'), '.,;:)]'), '')
 where lien is not null and lien !~ '^https?://[^[:space:]]+$';
alter table agenda.evenements enable trigger apres_evenement_notifier;



-- ===================== FIN : droits du rôle serveur =====================
grant all on all tables in schema agenda to service_role;
grant all on all sequences in schema agenda to service_role;
grant execute on all functions in schema agenda to service_role;

select 'Agenda installé dans le schéma « agenda »' as resultat,
       (select count(*) from information_schema.tables where table_schema = 'agenda') as tables,
       (select count(*) from cron.job where jobname like 'agenda-%') as taches_planifiees;
