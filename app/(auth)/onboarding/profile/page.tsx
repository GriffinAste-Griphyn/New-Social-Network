import { Input } from "@/components/ui/input"
import { AuthPage } from "@/components/app/auth-page"
import { AuthSubmitButton } from "@/components/app/auth-submit-button"
import { redirect } from "next/navigation"

import { getSession, isProfileComplete, resolveNextPath } from "@/lib/auth"
import { completeProfileAction, logoutAction } from "@/lib/auth-actions"

type ProfileOnboardingPageProps = {
  searchParams: Promise<{
    error?: string
    message?: string
    next?: string
  }>
}

export default async function ProfileOnboardingPage({
  searchParams,
}: ProfileOnboardingPageProps) {
  const session = await getSession()
  const params = await searchParams
  const nextPath = resolveNextPath(params.next, "/app")

  if (!session) {
    redirect(`/login?next=${encodeURIComponent(nextPath)}`)
  }

  if (isProfileComplete(session)) {
    redirect(nextPath)
  }

  return (
    <AuthPage
      label="Profile setup"
      title="Claim your handle"
      description="Choose how people see you on UBEYE."
      error={params.error}
      message={params.message}
    >
      <form action={completeProfileAction}>
        <input type="hidden" name="next" value={nextPath} />
        <input type="hidden" name="onboardingIntent" value="both" />
        <div>
          <label htmlFor="displayName">Display name</label>
          <Input id="displayName" name="displayName" required autoComplete="name" />
        </div>
        <div>
          <label htmlFor="handle">Handle</label>
          <Input
            id="handle"
            name="handle"
            required
            autoCapitalize="off"
            autoCorrect="off"
            autoComplete="username"
            spellCheck={false}
            placeholder="yourhandle"
          />
          <small>3–20 characters. Lowercase letters, numbers, periods, and underscores.</small>
        </div>
        <AuthSubmitButton idleLabel="Finish setup" pendingLabel="Saving..." />
      </form>
      <form action={logoutAction}>
        <button type="submit">Use a different account</button>
      </form>
    </AuthPage>
  )
}
