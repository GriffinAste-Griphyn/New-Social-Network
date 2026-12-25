import Link from "next/link"
import { Input } from "@/components/ui/input"
import { AuthPage } from "@/components/app/auth-page"
import { AuthSubmitButton } from "@/components/app/auth-submit-button"
import { requestPasswordResetAction } from "@/lib/auth-actions"

type ForgotPasswordPageProps = {
  searchParams: Promise<{
    error?: string
    message?: string
  }>
}

export default async function ForgotPasswordPage({
  searchParams,
}: ForgotPasswordPageProps) {
  const params = await searchParams

  return (
    <AuthPage
      label="Account recovery"
      title="Reset your password"
      description="Enter the email on your account and we’ll send a reset link if the account exists."
      error={params.error}
      message={params.message}
    >
      <form action={requestPasswordResetAction}>
        <div>
          <label htmlFor="email">Email</label>
          <Input id="email" name="email" type="email" autoComplete="email" required />
        </div>
        <AuthSubmitButton idleLabel="Send reset link" pendingLabel="Sending..." />
      </form>
      <Link href="/login">Back to sign in</Link>
    </AuthPage>
  )
}
