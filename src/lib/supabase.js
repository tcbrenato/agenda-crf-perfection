import { createClient } from '@supabase/supabase-js'

const url = import.meta.env.VITE_SUPABASE_URL
const cle = import.meta.env.VITE_SUPABASE_ANON_KEY

/** Vrai si les variables d'environnement Supabase sont renseignées. */
export const configurationOk = Boolean(url && cle && !String(url).includes('VOTRE-PROJET'))

// Lien reçu par email (invitation ou mot de passe oublié) : on lit le type
// AVANT que Supabase ne nettoie l'adresse.
const parametresLien = new URLSearchParams(
  (typeof window !== 'undefined' ? window.location.hash : '').replace(/^#/, '')
)
/** 'invite' | 'recovery' | null */
export const typeLienInitial = parametresLien.get('type')
/** Message d'erreur éventuel du lien (ex. lien expiré) */
export const erreurLienInitial = parametresLien.get('error_description')

// Connexion unique depuis le portail CRF (crfperfection.pro/espace) : #sso=<jeton à usage unique>.
// On retire le jeton de l'adresse tout de suite (historique, partage d'écran).
const jetonPortail = parametresLien.get('sso')
if (jetonPortail && typeof window !== 'undefined') {
  window.history.replaceState(null, '', window.location.pathname + window.location.search)
}
let connexionPortail = null

/** Schéma de la base : « public » (projet d'origine) ou « agenda » (projet du site crf-perfection-site). */
export const SCHEMA = import.meta.env.VITE_SUPABASE_SCHEMA || 'public'

export const supabase = configurationOk
  ? createClient(url, cle, {
      db: { schema: SCHEMA },
      auth: {
        persistSession: true,
        autoRefreshToken: true,
        detectSessionInUrl: true,
        flowType: 'implicit',
        storageKey: 'agenda-crf-auth'
      }
    })
  : null

/** Ouvre la session transmise par le portail (une seule fois, même si appelée plusieurs fois). */
export function connexionDepuisPortail() {
  if (!jetonPortail || !supabase) return Promise.resolve()
  if (!connexionPortail) {
    connexionPortail = supabase.auth
      .verifyOtp({ token_hash: jetonPortail, type: 'magiclink' })
      .catch(() => {})
  }
  return connexionPortail
}
