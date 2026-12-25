import { AuthPage, CredentialsForm } from "@/components/app/auth-page"
import type { Metadata } from "next"
import { redirect } from "next/navigation"

import {
  getSession,
  isProfileComplete,
  resolveNextPath,
} from "@/lib/auth"
import { creatorSignupAction } from "@/lib/auth-actions"

const defaultNextPath = "/creator/payouts"

export const metadata: Metadata = {
  title: "Create creator account | UBEYE",
  description: "Create a UBEYE creator account for payout setup.",
}

type CreatorSignupPageProps = {
  searchParams: Promise<{
    error?: string
    next?: string
  }>
}

export default async function CreatorSignupPage({
  searchParams,
}: CreatorSignupPageProps) {
  const params = await searchParams
  const nextPath = resolveNextPath(params.next, defaultNextPath)
  const session = await getSession()

  if (isProfileComplete(session)) {
    redirect(nextPath)
  }

  if (session) {
    redirect(`/onboarding/profile?next=${encodeURIComponent(nextPath)}`)
  }

  return (
    <AuthPage
      label="Creator signup"
      title="Create your account"
      description="Verify your email and claim your handle. You can connect Stripe from the payout page."
      error={params.error}
    >
      <CredentialsForm
        action={creatorSignupAction}
        next={nextPath}
        signup="user"
        alternateHref={`/creator/login?next=${encodeURIComponent(nextPath)}`}
      />
    </AuthPage>
  )
}
