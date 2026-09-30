import Image from "next/image"
import Link from "next/link"
import type { Metadata, Viewport } from "next"
import { ArrowRight, ArrowUpRight } from "lucide-react"

import { Button } from "@/components/ui/button"
import styles from "./advertise.module.css"

const signupHref = "/signup?next=%2Fadvertiser"
const portalHref = "/login?next=%2Fadvertiser"

export const metadata: Metadata = {
  title: "Advertise on UBEYE",
  description:
    "Put your brand behind real attention. Fund stories that mention your brand, set your spending limits, and follow the value on UBEYE.",
  alternates: { canonical: "/advertise" },
  openGraph: {
    title: "Advertise on UBEYE",
    description: "Put your brand behind real attention.",
    url: "/advertise",
  },
  twitter: {
    card: "summary",
    title: "Advertise on UBEYE",
    description: "Put your brand behind real attention.",
  },
}

export const viewport: Viewport = {
  themeColor: "#050505",
  colorScheme: "dark",
  viewportFit: "cover",
}

const steps = [
  {
    number: "01",
    title: "Make it your brand.",
    description: "Choose the names, handles, and hashtags you want to fund.",
  },
  {
    number: "02",
    title: "Set your limits.",
    description: "Add funds and set daily and monthly spending caps.",
  },
  {
    number: "03",
    title: "Follow the value.",
    description: "Track wallet activity and eligible creator payouts.",
  },
]

export default function AdvertisePage() {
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
          <Link href={portalHref} className={styles.headerSignIn}>
            Advertiser sign in <ArrowUpRight size={15} aria-hidden="true" />
          </Link>
        </div>
      </header>

      <main id="main" className={styles.main}>
        <div className={styles.hero}>
          <p className={styles.eyebrow}><span /> Advertise on UBEYE</p>
          <h1>Put your brand<br /><span>behind real attention.</span></h1>
          <p className={styles.description}>
            Back the stories that mention your brand. Share the value with the
            people creating them.
          </p>
          <div className={styles.actions}>
            <Button asChild className={styles.primaryAction}>
              <Link href={signupHref}>Start advertising <ArrowRight size={17} aria-hidden="true" /></Link>
            </Button>
            <Button asChild variant="outline" className={styles.secondaryAction}>
              <Link href={portalHref}>Sign in to your account</Link>
            </Button>
          </div>
        </div>

        <ol className={styles.steps} aria-label="How advertising works">
          {steps.map((step) => (
            <li key={step.number}>
              <span className={styles.stepNumber} aria-hidden="true">{step.number}</span>
              <div><h2>{step.title}</h2><p>{step.description}</p></div>
            </li>
          ))}
        </ol>
      </main>

      <footer className={styles.footer}>
        <span>The post-work income platform.</span>
        <nav aria-label="Legal"><Link href="/privacy">Privacy</Link><Link href="/terms">Terms</Link></nav>
      </footer>
    </div>
  )
}
