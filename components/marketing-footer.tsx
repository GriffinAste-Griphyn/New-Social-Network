import Link from "next/link"
import { NonTradVentureLink } from "@/components/non-trad-venture-link"
import styles from "./public-page.module.css"

export function MarketingFooter() {
  return (
    <footer className={styles.footer}>
      <div className={styles.row}>
        <NonTradVentureLink />
        <nav aria-label="Legal">
          <Link href="/privacy">Privacy</Link>
          <Link href="/terms">Terms</Link>
          <Link href="/community-guidelines">Community Guidelines</Link>
        </nav>
      </div>
    </footer>
  )
}
