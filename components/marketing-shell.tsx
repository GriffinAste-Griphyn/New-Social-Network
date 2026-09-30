import Image from "next/image"
import Link from "next/link"
import type { ReactNode } from "react"
import { ArrowUpRight } from "lucide-react"

import styles from "./marketing-shell.module.css"

type MarketingStep = {
  number: string
  title: string
  description: string
}

type MarketingShellProps = {
  eyebrow: string
  title: ReactNode
  description: string
  actions: ReactNode
  steps: MarketingStep[]
  stepsLabel: string
  footerCredit?: ReactNode
}

export function MarketingShell({
  eyebrow,
  title,
  description,
  actions,
  steps,
  stepsLabel,
  footerCredit = <span>The post-work income platform.</span>,
}: MarketingShellProps) {
  return (
    <div className={styles.page}>
      <div className={styles.backdrop} aria-hidden="true">
        <Image
          src="/ubeye/hero-manhattan-poster-v2.jpg"
          alt=""
          fill
          preload
          sizes="100vw"
          className={styles.backdropImage}
        />
        <div className={styles.backdropShade} />
      </div>

      <a href="#main" className={styles.skipLink}>Skip to content</a>
      <header className={styles.header}>
        <div className={styles.headerInner}>
          <Link href="/" className={styles.wordmark} aria-label="UBEYE home">UBEYE</Link>
          <Link href="/login?next=%2Fadvertiser" className={styles.headerSignIn}>
            Advertiser sign in <ArrowUpRight size={15} aria-hidden="true" />
          </Link>
        </div>
      </header>

      <main id="main" className={styles.main}>
        <div className={styles.hero}>
          <p className={styles.eyebrow}><span /> {eyebrow}</p>
          <h1>{title}</h1>
          <p className={styles.description}>{description}</p>
          <div className={styles.actions}>{actions}</div>
        </div>

        <ol className={styles.steps} aria-label={stepsLabel}>
          {steps.map((step) => (
            <li key={step.number}>
              <span className={styles.stepNumber} aria-hidden="true">{step.number}</span>
              <div><h2>{step.title}</h2><p>{step.description}</p></div>
            </li>
          ))}
        </ol>
      </main>

      <footer className={styles.footer}>
        {footerCredit}
        <nav aria-label="Legal"><Link href="/privacy">Privacy</Link><Link href="/terms">Terms</Link></nav>
      </footer>
    </div>
  )
}
