import { AuthPage, CredentialsForm } from "@/components/app/auth-page"
import type { Metadata } from "next"
import { redirect } from "next/navigation"

import { getSession, isProfileComplete } from "@/lib/auth"
import { signupAction } from "@/lib/auth-actions"

export const metadata: Metadata = {
  title: "Create advertiser account | UBEYE",
  description: "Create an advertiser account for UBEYE.",
}

type SignupPageProps = {
  searchParams: Promise<{
    error?: string
  }>
}

const advertiserNextPath = "/advertiser"

export default async function SignupPage({ searchParams }: SignupPageProps) {
  const params = await searchParams
  const session = await getSession()

  if (isProfileComplete(session)) {
    redirect(advertiserNextPath)
  }

  if (session) {
    redirect(`/onboarding/profile?next=${encodeURIComponent(advertiserNextPath)}`)
  }

  return (
    <AuthPage label="Advertiser signup" title="Create your account" error={params.error}>
      <CredentialsForm
        action={signupAction}
        next={advertiserNextPath}
        signup="advertiser"
        alternateHref="/login?next=%2Fadvertiser"
      />
    </AuthPage>
  )
}
