# Advertiser page

The public `/advertise` route is one compact screen using UBEYE's existing Manhattan backdrop, black canvas, Inter typography, #e01616 primary action, and 8px control corners. The page contains a short headline and explanation, signup/sign-in links, and a three-part explanation of brand signals, spending limits, and payout activity.

Both auth destinations preserve `next=/advertiser`. The page uses a static optimized image so there is no autoplay motion. Content can scroll on short screens or at increased text size; no height clipping is used.

Verification: ESLint and a focused strict TypeScript check pass. Browser checks confirm one-screen fit at 1440×900, 1280×720, 390×844, and 375×812, with no horizontal overflow. The background image loads and no Next.js error overlay appears.

## Production release — September 30, 2026

Live at https://www.ubeye.ai/advertise. Vercel deployment `dpl_AGCG4pJBnEnijKmv5st1Kn9Rk2HB` is Ready; deployment URL: https://new-social-network-hihlg3zma-griffin-astes-projects.vercel.app.

This deployment uses the verified release-467 source snapshot with exactly two changes: `app/advertise/page.tsx` and `app/advertise/advertise.module.css`. It was promoted only after release 467 was live, preserving its backend updates. Rollback target: `dpl_8QML5riVc4exp6Cq1jHbC1rQfN7a`.

Production build and TypeScript checks passed. Staged advertiser/home/signup/login requests returned HTTP 200, and staged/live app, image, and video health returned `ok: true`. Public production `/advertise` returns HTTP 200. Desktop and mobile browser checks verify the approved headline and single-screen layout. An immediate deployment-specific error scan returned no matching logs; this is a release smoke check, not a long-running observation.

## Homepage alignment — September 30, 2026

The homepage now shares the advertiser page's layout, dark Manhattan backdrop, typography, red actions, and three-part explanation. It preserves the UBEYE headline, original mission text, App Store link, advertiser links, and Non-Trad credit. The second explanation is now “Find your people.”

Live at https://www.ubeye.ai/. Vercel deployment `dpl_E9sK1tzSoBWcPiXY8JFwoDr6DFep` is Ready; deployment URL: https://new-social-network-r3oxaxu3d-griffin-astes-projects.vercel.app. It was built from the exact previous production source plus the two marketing routes, shared component and stylesheet, and removal of the obsolete advertiser stylesheet. No unrelated workspace changes were included. Rollback target: `dpl_AGCG4pJBnEnijKmv5st1Kn9Rk2HB`.

ESLint, production build, and TypeScript checks passed. Staged home, advertiser, signup, and login pages returned HTTP 200; application, image, and video health returned `ok: true`. Live browser checks at 1440×900 and 375×812 confirmed the new wording, loaded backdrop, and one-screen layout without horizontal overflow. An immediate deployment-specific error scan returned no matching logs.

## Next TestFlight release

This is a Next.js web page, not a screen bundled in the native iOS app. No Swift change or native build-number increment is needed for this redesign. The homepage alignment extracts the unchanged advertiser layout into `components/marketing-shell.tsx` and `components/marketing-shell.module.css`. Future Vercel release snapshots must include those shared files together with both `app/page.tsx` and `app/advertise/page.tsx`. The old `app/advertise/advertise.module.css` is no longer used. Deploying the older marketing-page override from the initial 467 snapshot would revert the redesign. The latest production deployment includes both the homepage and advertiser page.
