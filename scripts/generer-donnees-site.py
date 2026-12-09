"""Génère le script SQL de copie (comptes + données) de l'ancien projet vers le schéma
« agenda » du projet du site. Usage : python3 generer-donnees-site.py <dossier_export> <comptes.json> <sortie.sql>
- Les comptes gardent leur identifiant et leur mot de passe (chiffré).
- Un email déjà présent sur le site (ex. contact@crfperfection.pro) garde le compte du site :
  les données de l'agenda y sont rattachées.
- Les déclencheurs sont suspendus pendant la copie : aucun email ni notification n'est envoyé."""
import json, sys, pathlib

dossier, fichier_comptes, sortie = map(pathlib.Path, sys.argv[1:4])
ANCIEN, SITE = 'bvewhdjqlbxbuwthhzqr', 'ivgxquhehuxqdxgnbmvf'
comptes = json.load(open(fichier_comptes))

ORDRE = ['profils', 'projets', 'taches', 'attributions', 'etapes', 'commentaires', 'historique',
         'demandes_report', 'pieces_jointes', 'conversations', 'participants', 'messages', 'lectures',
         'evenements', 'evenement_participants', 'notifications', 'journal_rappels',
         'journal_rappels_reunions', 'journal_envois', 'preferences_rappels', 'abonnements_push']
IDENTITE = {'historique', 'notifications', 'messages', 'journal_rappels', 'demandes_report'}

def lit(v):
    return 'null' if v is None else "'" + str(v).replace("'", "''") + "'"

out = ["""-- =====================================================================
--  AGENDA CRF PERFECTION — COPIE DES COMPTES ET DES DONNÉES DANS LE PROJET DU SITE
--  À exécuter UNE fois, APRÈS 01_structure_agenda.sql, dans SQL Editor.
--  ⚠ Contient les mots de passe CHIFFRÉS des membres : supprimez ce fichier après usage.
-- =====================================================================
begin;

-- 1. Comptes (même identifiant, même mot de passe). Email déjà présent sur le site : on garde le compte du site.
create temp table _comptes (ancien uuid, email text, nouveau uuid) on commit drop;
"""]
for c in comptes:
    meta = dict(c.get('raw_user_meta_data') or {}); meta.pop('agenda', None)
    app = dict(c.get('raw_app_meta_data') or {"provider": "email", "providers": ["email"]}); app['agenda'] = True
    out.append(f"""insert into auth.users (instance_id, id, aud, role, email, encrypted_password, email_confirmed_at, invited_at,
  created_at, updated_at, last_sign_in_at, raw_app_meta_data, raw_user_meta_data, banned_until,
  confirmation_token, recovery_token, email_change_token_new, email_change, email_change_token_current,
  phone_change, phone_change_token, reauthentication_token)
select '00000000-0000-0000-0000-000000000000', {lit(c['id'])}, 'authenticated', 'authenticated', {lit(c['email'])},
  {lit(c['encrypted_password'])}, {lit(c['email_confirmed_at'])}, {lit(c['invited_at'])}, {lit(c['created_at'])}, now(),
  {lit(c['last_sign_in_at'])}, {lit(json.dumps(app))}::jsonb,
  {lit(json.dumps(meta, ensure_ascii=False))}::jsonb, {lit(c['banned_until'])}, '', '', '', '', '', '', '', ''
where not exists (select 1 from auth.users where lower(email) = lower({lit(c['email'])}));
insert into auth.identities (provider_id, user_id, identity_data, provider, last_sign_in_at, created_at, updated_at)
select {lit(c['id'])}, {lit(c['id'])}, jsonb_build_object('sub', {lit(c['id'])}, 'email', {lit(c['email'])}, 'email_verified', true),
  'email', {lit(c['last_sign_in_at'])}, {lit(c['created_at'])}, now()
where exists (select 1 from auth.users where id = {lit(c['id'])}::uuid)
  and not exists (select 1 from auth.identities where user_id = {lit(c['id'])}::uuid);
insert into _comptes select {lit(c['id'])}::uuid, {lit(c['email'])}, (select id from auth.users where lower(email) = lower({lit(c['email'])}));
""")

out.append("""
-- Remplace les identifiants des comptes déjà présents sur le site, et l'adresse de l'ancien projet
create or replace function pg_temp.adapter(t text) returns text language plpgsql as $f$
declare r record;
begin
  for r in select ancien, nouveau from _comptes where ancien <> nouveau loop
    t := replace(t, r.ancien::text, r.nouveau::text);
  end loop;
  return replace(t, '""" + ANCIEN + """', '""" + SITE + """');
end $f$;

-- 2. Données (déclencheurs suspendus : ni email, ni notification, ni historique en double)
-- Profils vides créés automatiquement à la création des comptes : remplacés par les vrais profils
delete from agenda.profils where id in (select nouveau from _comptes);
-- Discussion « Général » vide créée par la structure : remplacée par la vraie (avec ses messages)
delete from agenda.conversations where cle = 'general' and not exists (select 1 from agenda.messages m where m.conversation_id = agenda.conversations.id);
""")
for t in ORDRE:
    out.append(f"alter table agenda.{t} disable trigger user;\n")

for t in ORDRE:
    f = dossier / 'tables' / f'{t}.json'
    lignes = json.load(open(f)) if f.exists() else []
    if not lignes:
        out.append(f"-- {t} : vide\n")
        continue
    texte = json.dumps(lignes, ensure_ascii=False)
    assert '$donnees$' not in texte
    over = ' overriding system value' if t in IDENTITE else ''
    out.append(f"""insert into agenda.{t}{over}
select * from jsonb_populate_recordset(null::agenda.{t}, pg_temp.adapter($donnees${texte}$donnees$)::jsonb);
""")

for t in ORDRE:
    out.append(f"alter table agenda.{t} enable trigger user;\n")

out.append("""
-- Clés des conversations privées recalculées (un identifiant de compte a pu changer)
update agenda.conversations c
   set cle = (select min(p.profil_id::text) || ':' || max(p.profil_id::text) from agenda.participants p where p.conversation_id = c.id)
 where c.type = 'directe' and (select count(*) from agenda.participants p where p.conversation_id = c.id) = 2;

-- 3. Compteurs (prochain N° de tâche, identifiants automatiques)
select setval('agenda.taches_numero_seq', coalesce((select max(numero) from agenda.taches), 0) + 1, false);
""")
for t in sorted(IDENTITE):
    out.append(f"select setval(pg_get_serial_sequence('agenda.{t}', 'id'), coalesce((select max(id) from agenda.{t}), 0) + 1, false);\n")

out.append("""
commit;

-- 4. Contrôle
select (select count(*) from agenda.profils) as profils, (select count(*) from agenda.taches) as taches,
       (select count(*) from agenda.attributions) as attributions, (select count(*) from agenda.commentaires) as commentaires,
       (select count(*) from agenda.messages) as messages, (select count(*) from agenda.evenements) as reunions,
       (select string_agg(email, ', ') from agenda.profils p where not exists (select 1 from auth.users u where u.id = p.id)) as profils_sans_compte;
""")
sortie.write_text(''.join(out))
print('OK', sortie, round(sortie.stat().st_size / 1024), 'Ko')
