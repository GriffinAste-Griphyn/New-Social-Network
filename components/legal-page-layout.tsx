import { PublicPage } from "./public-page"
import page from "./public-page.module.css"
import styles from "./legal-page-layout.module.css"

type LegalPageLayoutProps = {
  eyebrow: string
  title: string
  intro: string
  lastUpdated: string
  sections: { title: string; body: string[] }[]
  contactTitle: string
  contactBody: string
}

export function LegalPageLayout({
  eyebrow, title, intro, lastUpdated, sections, contactTitle, contactBody,
}: LegalPageLayoutProps) {
  const index = (
    <nav aria-label="On this page" className={styles.links}>
      {sections.map((section, i) => (
        <a key={section.title} href={`#section-${i + 1}`}>{section.title}</a>
      ))}
      <a href="#contact">{contactTitle}</a>
    </nav>
  )

  return (
    <PublicPage>
      <header className={page.intro}>
        <p className={page.eyebrow}>{eyebrow}</p>
        <h1>{title}</h1>
        <p className={page.description}>{intro}</p>
        <p className={styles.updated}>Last updated: {lastUpdated}</p>
      </header>
      <div className={styles.document}>
        <aside className={styles.sidebar}>
          <p className={page.eyebrow}>On this page</p>
          {index}
        </aside>
        <details className={styles.mobileIndex}>
          <summary>On this page</summary>
          {index}
        </details>
        <article className={styles.article}>
          {sections.map((section, i) => (
            <section key={section.title} id={`section-${i + 1}`}>
              <span aria-hidden="true">{String(i + 1).padStart(2, "0")}</span>
              <div>
                <h2>{section.title}</h2>
                {section.body.map(paragraph => <p key={paragraph}>{paragraph}</p>)}
              </div>
            </section>
          ))}
          <section id="contact">
            <span>Contact</span>
            <div>
              <h2>{contactTitle}</h2>
              <p>{contactBody}</p>
            </div>
          </section>
        </article>
      </div>
    </PublicPage>
  )
}
