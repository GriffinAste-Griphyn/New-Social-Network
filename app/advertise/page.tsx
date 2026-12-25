import Link from "next/link"
import type { Metadata, Viewport } from "next"
import { ArrowRight } from "lucide-react"

import { Button } from "@/components/ui/button"
import { MarketingShell } from "@/components/marketing-shell"
import shell from "@/components/marketing-shell.module.css"
import styles from "./advertise.module.css"

const title = "Advertise on UBEYE"
const description = "Run video ads in The Daily or sponsor stories that mention your brand."

export const metadata: Metadata = {
  title,
  description,
  alternates: { canonical: "/advertise" },
  openGraph: { title, description, url: "/advertise" },
  twitter: { card: "summary", title, description },
}

export const viewport: Viewport = {
  themeColor: "#050505",
  colorScheme: "dark",
  viewportFit: "cover",
}

const steps = [
  {
    number: "01",
    title: "Get started",
    description: "Create your advertiser account.",
  },
  {
    number: "02",
    title: "Set a budget",
    description: "Choose how much to spend each day.",
  },
  {
    number: "03",
    title: "Track spend",
    description: "Review charges and creator payouts.",
  },
]

export default function AdvertisePage() {
  return (
    <div className={styles.advertise}>
      <MarketingShell
        eyebrow="For brands"
        title={title}
        description={description}
        steps={steps}
        stepsLabel="How advertising works"
        actions={
          <Button asChild className={shell.primaryAction}>
            <Link href="/signup?next=%2Fadvertiser">
              Start advertising <ArrowRight size={17} aria-hidden="true" />
            </Link>
          </Button>
        }
      />
    </div>
  )
}
