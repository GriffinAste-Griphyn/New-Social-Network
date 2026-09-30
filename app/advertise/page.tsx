import Link from "next/link"
import type { Metadata, Viewport } from "next"
import { ArrowRight } from "lucide-react"

import { Button } from "@/components/ui/button"
import { MarketingShell } from "@/components/marketing-shell"
import styles from "@/components/marketing-shell.module.css"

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
    <MarketingShell
      eyebrow="Advertise on UBEYE"
      title={<>Put your brand<br /><span>behind real attention.</span></>}
      description="Back the stories that mention your brand. Share the value with the people creating them."
      steps={steps}
      stepsLabel="How advertising works"
      actions={
        <>
          <Button asChild className={styles.primaryAction}>
            <Link href={signupHref}>Start advertising <ArrowRight size={17} aria-hidden="true" /></Link>
          </Button>
          <Button asChild variant="outline" className={styles.secondaryAction}>
            <Link href={portalHref}>Sign in to your account</Link>
          </Button>
        </>
      }
    />
  )
}
