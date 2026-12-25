import type { Metadata } from "next"
import { ArrowUpRight } from "lucide-react"

import { PublicPage } from "@/components/public-page"
import styles from "@/components/public-page.module.css"
import { mobileAppHref } from "@/lib/marketing"

export { publicViewport as viewport } from "@/components/public-page"

export const metadata: Metadata = {
  title: "Get UBEYE for iPhone",
  description: "Download UBEYE on the App Store to share stories and build your @handle.",
  alternates: { canonical: "/app" },
}

export default function MobileAppPage() {
  return (
    <PublicPage>
      <section className={`${styles.intro} ${styles.center}`}>
        <p className={styles.eyebrow}>iPhone app</p>
        <h1>Get UBEYE</h1>
        <p className={styles.description}>Share your stories and build your @handle.</p>
        <a className={styles.primary} href={mobileAppHref}>
          Download on the App Store <ArrowUpRight size={16} aria-hidden />
        </a>
      </section>
    </PublicPage>
  )
}
