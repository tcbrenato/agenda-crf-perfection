// Logiciels et espaces de CRF Perfection accessibles depuis l'agenda (liens externes).
// « admin » : visible seulement par le compte Administration.
export const APPLICATIONS = [
  { url: 'https://crfperfection.pro/espace/', libelle: 'Portail CRF Perfection', court: 'Portail CRF', detail: 'Tous les espaces de travail', icone: 'portail' },
  { url: 'https://crfperfection.pro/secretariat', libelle: 'Secrétariat (courriers)', court: 'Secrétariat', detail: 'Saisie et suivi des courriers', icone: 'courrier' },
  { url: 'https://crfperfection.pro/admin', libelle: 'Administration du site', court: 'Admin du site', detail: 'Inscriptions, formateurs, contenus', icone: 'admin', reserve: 'admin' },
  { url: 'https://crfperfection.pro', libelle: 'Site web CRF Perfection', court: 'Site web', detail: 'crfperfection.pro', icone: 'site' }
]

export function applicationsVisibles(admin) {
  return APPLICATIONS.filter((a) => a.reserve !== 'admin' || admin)
}
