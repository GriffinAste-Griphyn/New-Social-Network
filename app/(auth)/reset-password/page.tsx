import Link from "next/link"
import { PasswordInput } from "@/components/app/password-input"
import { AuthPage } from "@/components/app/auth-page"
import { AuthSubmitButton } from "@/components/app/auth-submit-button"
import { resetPasswordAction } from "@/lib/auth-actions"

type ResetPasswordPageProps = {
  searchParams: Promise<{
    error?: string
    token?: string
  }>
}

export default async function ResetPasswordPage({
  searchParams,
}: ResetPasswordPageProps) {
  const params = await searchParams
  const token = typeof params.token === "string" ? params.token : ""

  return (
    <AuthPage
      label="Account recovery"
      title="Choose a new password"
      description="Reset links expire after 1 hour and can only be used once."
      error={params.error}
      message={!token ? "This reset link is missing a token. Request a new reset link." : undefined}
    >
      {token && (
        <form action={resetPasswordAction}>
          <input type="hidden" name="token" value={token} />
          <div>
            <label htmlFor="password">New password</label>
            <PasswordInput id="password" name="password" autoComplete="new-password" required />
            <small>Use at least 8 characters.</small>
          </div>
          <AuthSubmitButton idleLabel="Update password" pendingLabel="Updating..." />
        </form>
      )}
      <Link href="/forgot-password">Request another link</Link>
    </AuthPage>
  )
}
