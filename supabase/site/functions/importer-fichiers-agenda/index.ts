// =====================================================================
//  Fonction Edge TEMPORAIRE « importer-fichiers-agenda » — migration de l'agenda
//  Copie les pièces jointes et photos de l'ancien projet de l'agenda vers le
//  stockage du projet du site (mêmes noms d'espaces, mêmes chemins).
//  Appelée une seule fois depuis SQL Editor (script 03_fichiers.sql), puis à SUPPRIMER.
//  N'accepte que des fichiers venant de l'ancien projet : elle ne peut rien faire d'autre.
//  ⚠ Déployer avec « Verify JWT » désactivé.
// =====================================================================
import { createClient } from 'npm:@supabase/supabase-js@2'

const ORIGINE = 'https://bvewhdjqlbxbuwthhzqr.supabase.co/storage/v1/'
const ESPACES = ['pieces-jointes', 'avatars']

Deno.serve(async (req) => {
  if (req.method !== 'POST') return new Response('POST uniquement', { status: 405 })
  const admin = createClient(Deno.env.get('SUPABASE_URL')!, Deno.env.get('SUPABASE_SERVICE_ROLE_KEY')!, {
    auth: { persistSession: false, autoRefreshToken: false }
  })
  let corps: { fichiers?: { bucket: string; chemin: string; url: string }[] }
  try {
    corps = await req.json()
  } catch {
    return Response.json({ erreur: 'Requête invalide' }, { status: 400 })
  }
  const resultats: { fichier: string; ok: boolean; erreur?: string }[] = []
  for (const f of corps.fichiers ?? []) {
    const nom = `${f.bucket}/${f.chemin}`
    if (!ESPACES.includes(f.bucket) || !String(f.url).startsWith(ORIGINE) || f.chemin.includes('..')) {
      resultats.push({ fichier: nom, ok: false, erreur: 'refusé' })
      continue
    }
    try {
      const reponse = await fetch(f.url)
      if (!reponse.ok) throw new Error(`téléchargement ${reponse.status}`)
      const contenu = await reponse.blob()
      const { error } = await admin.storage.from(f.bucket).upload(f.chemin, contenu, {
        contentType: reponse.headers.get('content-type') ?? undefined,
        upsert: true
      })
      if (error) throw error
      resultats.push({ fichier: nom, ok: true })
    } catch (e) {
      resultats.push({ fichier: nom, ok: false, erreur: (e as Error).message })
    }
  }
  return Response.json({ copies: resultats.filter((r) => r.ok).length, total: resultats.length, resultats })
})
