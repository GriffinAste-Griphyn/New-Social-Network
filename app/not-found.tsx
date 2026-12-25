import Link from "next/link"
import { PublicPage } from "@/components/public-page"
import styles from "@/components/public-page.module.css"

export { publicViewport as viewport } from "@/components/public-page"

export default function NotFound() {
  return (
    <PublicPage>
      <section className={`${styles.intro} ${styles.center}`}>
        <p className={styles.eyebrow}>404</p>
        <h1>Page not found</h1>
        <Link className={styles.primary} href="/">Back to UBEYE</Link>
      </section>
    </PublicPage>
  )
}
