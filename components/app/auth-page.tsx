import type { ReactNode } from "react"
import Link from "next/link"

import { PublicPage } from "@/components/public-page"
import page from "@/components/public-page.module.css"
import { Input } from "@/components/ui/input"
import { AuthSubmitButton } from "./auth-submit-button"
import { PasswordInput } from "./password-input"
import styles from "./auth-page.module.css"

type AuthPageProps = {
  label: string
  title: string
  description?: string
  error?: string
  message?: string
  children: ReactNode
}

export function AuthPage({ label, title, description, error, message, children }: AuthPageProps) {
  return (
    <PublicPage account>
      <section className={styles.panel}>
        <p className={page.eyebrow}>{label}</p>
        <h1>{title}</h1>
        {description && <p className={styles.description}>{description}</p>}
        {error && <p role="alert" className={styles.error}>{error}</p>}
        {message && <p role="status" className={styles.message}>{message}</p>}
        {children}
      </section>
    </PublicPage>
  )
}

type CredentialsFormProps = {
  action: (data: FormData) => Promise<void>
  next: string
  signup?: "advertiser" | "user"
  alternateHref?: string
  alternateLabel?: string
}

export function CredentialsForm({ action, next, signup, alternateHref, alternateLabel }: CredentialsFormProps) {
  return (
    <>
      <form action={action}>
        <input type="hidden" name="next" value={next} />
        {signup && <input type="hidden" name="accountType" value={signup} />}
        <div>
          <label htmlFor="email">Email</label>
          <Input id="email" name="email" type="email" autoComplete="email" required />
        </div>
        <div>
          <div className={styles.passwordLabel}>
            <label htmlFor="password">Password</label>
            {!signup && <Link href="/forgot-password">Forgot password?</Link>}
          </div>
          <PasswordInput
            id="password"
            name="password"
            autoComplete={signup ? "new-password" : "current-password"}
            required
          />
        </div>
        <AuthSubmitButton
          idleLabel={signup ? "Create account" : "Sign in"}
          pendingLabel={signup ? "Creating..." : "Signing in..."}
        />
      </form>
      {alternateHref && <Link href={alternateHref}>{alternateLabel ?? "Sign in"}</Link>}
    </>
  )
}
