import type { Metadata } from "next"
import { PublicPage } from "@/components/public-page"
import page from "@/components/public-page.module.css"
import styles from "@/components/legal-page-layout.module.css"

export { publicViewport as viewport } from "@/components/public-page"

export const metadata: Metadata = {
  title: "The Daily Rules | UBEYE",
  description:
    "Eligibility and rules summary for The Daily sponsored video pool.",
}

const rules = [
  "The Daily is available only in the native UBEYE iOS app at launch.",
  "The Daily is intended for eligible U.S. users who are 18 years of age or older.",
  "Each eligible user may receive no more than one entry per Daily period.",
  "A Daily period runs from 12:00 AM Eastern Time to the following 12:00 AM Eastern Time, with the drawing targeted for 12:10 AM Eastern Time.",
  "A user must complete the required Daily sponsor video sequence to receive an in-app entry unless official production rules provide an alternate entry method.",
  "Five winners are targeted for each Daily drawing when at least five eligible entries exist. Winners split 75% of recognized Daily advertiser funds equally, subject to fraud, identity, payment, tax, and compliance review.",
  "Payouts may be delayed, withheld, reversed, or voided for suspected fraud, ineligible accounts, chargebacks, payment processor issues, tax requirements, or legal compliance.",
  "No purchase is required to use UBEYE. Full production official rules should be reviewed before real-money Daily payouts are launched.",
]

export default function DailyRulesPage() {
  return (
    <PublicPage>
      <header className={page.intro}>
        <p className={page.eyebrow}>The Daily</p>
        <h1>Rules summary</h1>
        <p className={page.description}>
          This page summarizes the intended launch rules for The Daily. It is
          not a substitute for final legal review or production official rules.
        </p>
      </header>
      <ol className={styles.rules}>
        {rules.map(rule => <li key={rule}>{rule}</li>)}
      </ol>
      <p className={page.description}>
        Apple is not a sponsor of, involved in, or responsible for The
        Daily, entries, winner selection, rewards, payment processing, or
        payouts.
      </p>
    </PublicPage>
  )
}
