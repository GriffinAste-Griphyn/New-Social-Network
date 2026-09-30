import Link from "next/link"
import type { Metadata, Viewport } from "next"
import { ArrowRight } from "lucide-react"

import { Button } from "@/components/ui/button"
import { NonTradVentureLink } from "@/components/non-trad-venture-link"
import { MarketingShell } from "@/components/marketing-shell"
import styles from "@/components/marketing-shell.module.css"

const mobileAppHref = "https://apps.apple.com/us/app/ubeye/id6768760562"

export const metadata: Metadata = {
  title: "UBEYE | The post-work income platform",
  description: "UBEYE | The post-work income platform",
  alternates: {
    canonical: "/",
  },
  openGraph: {
    title: "UBEYE | The post-work income platform",
    description: "UBEYE | The post-work income platform",
    url: "/",
    siteName: "UBEYE",
    type: "website",
  },
  twitter: {
    card: "summary",
    title: "UBEYE | The post-work income platform",
    description: "UBEYE | The post-work income platform",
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
    title: "Share your stories.",
    description: "Post the moments that make up your day.",
  },
  {
    number: "02",
    title: "Find your people.",
    description: "Watch stories from the people you follow.",
  },
  {
    number: "03",
    title: "Share in the value.",
    description: "Advertisers fund activity. Eligible users can share in the value they create.",
  },
]

export default function HomePage() {
  return (
    <MarketingShell
      eyebrow="The post-work income platform"
      title="UBEYE"
      description="In the pursuit of AGI, human attention and consciousness will become the new gold. UBEYE is a social experiment in wealth redistribution."
      steps={steps}
      stepsLabel="How UBEYE works"
      footerCredit={<NonTradVentureLink />}
      actions={
        <>
          <Button asChild className={styles.primaryAction}>
            <a href={mobileAppHref}>Get the app <ArrowRight size={17} aria-hidden="true" /></a>
          </Button>
          <Button asChild variant="outline" className={styles.secondaryAction}>
            <Link href="/advertise">Advertise on UBEYE</Link>
          </Button>
        </>
      }
    />
  )
}
