import { IconeCourrier, IconeGlobe, IconeGrille, IconeGroupe, IconeLienExterne } from './Icones'
import { applicationsVisibles } from '../lib/applications'

const dansLePortail = typeof window !== 'undefined' && window.self !== window.top

const ICONES = { portail: IconeGrille, courrier: IconeCourrier, admin: IconeGroupe, site: IconeGlobe }

// variante « laterale » : barre latérale ordinateur ; « liste » : page Mon compte
export default function LiensApplications({ admin, variante = 'liste' }) {
  // Affiché dans le portail CRF (logiciel unique) : le menu du portail donne déjà accès aux autres espaces
  if (dansLePortail) return null
  const apps = applicationsVisibles(admin)
  if (variante === 'laterale') {
    return (
      <div className="barre-laterale__apps">
        <div className="barre-laterale__intertitre">Logiciels CRF</div>
        {apps.map(({ url, libelle, court, icone }) => {
          const Icone = ICONES[icone]
          return (
            <a key={url} href={url} target="_blank" rel="noopener noreferrer" className="lien-lateral" title={`Ouvrir ${libelle} dans un nouvel onglet`}>
              <Icone /> {court} <IconeLienExterne className="lien-lateral__externe" />
            </a>
          )
        })}
      </div>
    )
  }
  return (
    <>
      <h2 className="titre-section">Logiciels CRF Perfection</h2>
      <nav className="carte liste-reglages" style={{ padding: '0 14px' }}>
        {apps.map(({ url, libelle, detail, icone }) => {
          const Icone = ICONES[icone]
          return (
            <a key={url} href={url} target="_blank" rel="noopener noreferrer">
              <Icone />
              <span style={{ minWidth: 0 }}>
                <span style={{ display: 'block' }}>{libelle}</span>
                <span className="texte-doux texte-tres-petit" style={{ display: 'block', fontWeight: 400 }}>{detail}</span>
              </span>
              <IconeLienExterne className="chevron" />
            </a>
          )
        })}
      </nav>
    </>
  )
}
