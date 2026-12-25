import { AuthPage, CredentialsForm } from "@/components/app/auth-page"
import type { Metadata } from "next"
import { redirect } from "next/navigation"

import {
  getSession,
  isProfileComplete,
  resolveNextPath,
} from "@/lib/auth"
import { creatorLoginAction } from "@/lib/auth-actions"

const defaultNextPath = "/creator/payouts"

export const metadata: Metadata = {
  title: "Sign in | UBEYE",
  description: "Sign in to your UBEYE account.",
}

type CreatorLoginPageProps = {
  searchParams: Promise<{
    error?: string
    message?: string
    next?: string
  }>
}

export default async function CreatorLoginPage({
  searchParams,
}: CreatorLoginPageProps) {
  const params = await searchParams
  const nextPath = resolveNextPath(params.next, defaultNextPath)
  const forHandle = nextPath === "/handle" || nextPath.startsWith("/handle?")
  const session = await getSession()

  if (isProfileComplete(session)) {
    redirect(nextPath)
  }

  if (session) {
    redirect(`/onboarding/profile?next=${encodeURIComponent(nextPath)}`)
  }

  return (
    <AuthPage
      label={forHandle ? "Handle sign in" : "Creator payout sign in"}
      title="Welcome back"
      description={forHandle
        ? "Sign in to manage your library or ask a question. Only approved entries can be used in answers."
        : "Connect Stripe, review payout readiness, and view eligible earnings."}
      error={params.error}
      message={params.message}
    >
      <CredentialsForm
        action={creatorLoginAction}
        next={nextPath}
        alternateHref={`/creator/signup?next=${encodeURIComponent(nextPath)}`}
        alternateLabel="Create creator account"
      />
    </AuthPage>
  )
}
