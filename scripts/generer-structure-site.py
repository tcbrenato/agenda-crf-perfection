"""Assemble les migrations 0001 à 0013 en un script pour le projet du site
(crf-perfection-site) : tout l'agenda vit dans le schéma « agenda »."""
import re, pathlib

racine = pathlib.Path(__file__).resolve().parent.parent
REF_ANCIEN, REF_SITE = 'bvewhdjqlbxbuwthhzqr', 'ivgxquhehuxqdxgnbmvf'

entete = f"""-- =====================================================================
--  AGENDA CRF PERFECTION — INSTALLATION DANS LE PROJET DU SITE
--  Projet : crf-perfection-site ({REF_SITE})
--  Tout l'agenda vit dans le schéma « agenda » : les tables du site
--  (schéma public) ne sont pas touchées.
--  À exécuter UNE fois dans SQL Editor. Ne contient aucune donnée.
-- =====================================================================

create schema if not exists agenda;
grant usage on schema agenda to anon, authenticated, service_role;

create extension if not exists pg_cron;
create extension if not exists pg_net;

"""

morceaux = [entete]
for f in sorted((racine / 'supabase/migrations').glob('00*.sql')):
    sql = f.read_text()
    # vérifications finales des migrations (affichages) : inutiles ici
    sql = re.sub(r"\n-- Vérification[^\n]*\nselect [^;]*;\n?", "\n", sql)
    sql = re.sub(r"\nselect titre, lien from public\.evenements where not annule;\n?", "\n", sql)
    sql = re.sub(r"\nselect jobid, jobname, schedule from cron\.job where jobname = 'agenda-rappels-quotidiens';\n?", "\n", sql)
    sql = re.sub(r"\nselect policyname, cmd from pg_policies[^;]*;\n?", "\n", sql)
    sql = sql.replace('create extension if not exists pg_cron;\n', '').replace('create extension if not exists pg_net;\n', '')
    # schéma dédié
    sql = sql.replace('public.', 'agenda.')
    # projet du site
    sql = sql.replace(REF_ANCIEN, REF_SITE)
    # noms uniques dans les objets partagés avec le site
    sql = re.sub(r'\bsur_creation_utilisateur\b', 'agenda_sur_creation_utilisateur', sql)
    for nom in ['pj_fichiers_lecture', 'pj_fichiers_ajout', 'pj_fichiers_suppression',
                'avatars_ajout', 'avatars_modif', 'avatars_suppression', 'avatars_lecture']:
        sql = sql.replace(f'"{nom}"', f'"agenda_{nom}"')
    morceaux.append(f"\n-- ===================== {f.name} =====================\n" + sql)

script = ''.join(morceaux)

# Profil créé automatiquement UNIQUEMENT pour les comptes de l'agenda
# (marque posée par le serveur dans raw_app_meta_data) — les comptes du site ne sont pas concernés.
ancien = """as $$
begin
  insert into agenda.profils (id, email, nom_complet)"""
nouveau = """as $$
begin
  -- Seuls les comptes marqués « agenda » PAR LE SERVEUR (raw_app_meta_data, que l'utilisateur
  -- ne peut pas modifier) reçoivent un profil. Les comptes du site n'en reçoivent pas.
  if coalesce(new.raw_app_meta_data ->> 'agenda', '') <> 'true' then
    return new;
  end if;
  insert into agenda.profils (id, email, nom_complet)"""
assert ancien in script, 'fonction de création de profil introuvable'
script = script.replace(ancien, nouveau, 1)

script += """

-- ===================== FIN : droits du rôle serveur =====================
grant all on all tables in schema agenda to service_role;
grant all on all sequences in schema agenda to service_role;
grant execute on all functions in schema agenda to service_role;

select 'Agenda installé dans le schéma « agenda »' as resultat,
       (select count(*) from information_schema.tables where table_schema = 'agenda') as tables,
       (select count(*) from cron.job where jobname like 'agenda-%') as taches_planifiees;
"""
(racine / 'supabase/site/01_structure_agenda.sql').write_text(script)
print('OK', len(script), 'caractères')
