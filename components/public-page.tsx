import type { ReactNode } from "react"
import type { Viewport } from "next"
import Link from "next/link"
import { ArrowUpRight } from "lucide-react"

import { mobileAppHref } from "@/lib/marketing"
import { MarketingFooter } from "./marketing-footer"
import styles from "./public-page.module.css"

export const publicViewport: Viewport = {
  themeColor: "#050505",
  colorScheme: "dark",
  viewportFit: "cover",
}

export function PublicPage({ children, account = false }: { children: ReactNode; account?: boolean }) {
  return (
    <div className={styles.page}>
      <a className={styles.skip} href="#main">Skip to content</a>
      <header className={styles.header}>
        <div className={styles.row}>
          <Link href="/" aria-label="UBEYE home" className={styles.logo}>UBEYE</Link>
          <nav aria-label="Main navigation">
            {account ? <Link href="/">Back to site</Link> : (
              <>
                <Link href="/advertise">For brands</Link>
                <a href={mobileAppHref}>Get the app <ArrowUpRight size={14} aria-hidden /></a>
              </>
            )}
          </nav>
        </div>
      </header>
      <main id="main" className={styles.main}>{children}</main>
      <MarketingFooter />
    </div>
  )
}
