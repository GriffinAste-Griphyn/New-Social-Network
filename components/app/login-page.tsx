import { AuthPage, CredentialsForm } from "@/components/app/auth-page"
import type { Metadata } from "next"
import { redirect } from "next/navigation"

import { getSession, isProfileComplete, resolveNextPath } from "@/lib/auth"
import { loginAction } from "@/lib/auth-actions"

export type LoginSearchParams = {
  error?: string
  message?: string
  next?: string
}

type LoginPageViewProps = {
  defaultNextPath?: "/admin" | "/advertiser"
  searchParams: Promise<LoginSearchParams>
}

export async function generateLoginMetadata(
  searchParams: Promise<LoginSearchParams>,
  defaultNextPath: "/admin" | "/advertiser" = "/advertiser",
): Promise<Metadata> {
  const params = await searchParams
  const nextPath = resolveNextPath(params.next, defaultNextPath)

  if (nextPath === "/admin") {
    return {
      title: "Admin login | UBEYE",
      description: "Sign in to the UBEYE admin portal.",
    }
  }

  return {
    title: "Advertiser sign in | UBEYE",
    description: "Sign in to the UBEYE advertiser portal.",
  }
}

export async function LoginPageView({
  defaultNextPath = "/advertiser",
  searchParams,
}: LoginPageViewProps) {
  const params = await searchParams
  const nextPath = resolveNextPath(params.next, defaultNextPath)
  const isAdminLogin = nextPath === "/admin"
  const session = await getSession()

  if (isProfileComplete(session)) {
    redirect(nextPath)
  }

  if (session) {
    redirect(`/onboarding/profile?next=${encodeURIComponent(nextPath)}`)
  }

  return (
    <AuthPage
      label={isAdminLogin ? "Admin login" : "Advertiser sign in"}
      title="Welcome back"
      description={isAdminLogin ? "Access UBEYE marketplace operations." : "Access the desktop tools for advertiser accounts."}
      error={params.error}
      message={params.message}
    >
      <CredentialsForm
        action={loginAction}
        next={nextPath}
        alternateHref={isAdminLogin ? undefined : "/signup?next=%2Fadvertiser"}
        alternateLabel="Create advertiser account"
      />
    </AuthPage>
  )
}
