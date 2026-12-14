# PataFix on Cloudflare Pages

- Repository root, production branch `main`, framework preset **None**.
- Build command: `node build-pages.mjs`. Output directory: `.pages-output`.
- No Cloudflare environment secrets or Pages Functions. Keep the existing Supabase project (`ixxnjxqwbpetdituqvyp`) and its Edge Functions, Daraja callbacks, credentials, and data.
- Add the assigned production Pages origin with its trailing slash to Supabase **Authentication > URL Configuration > Redirect URLs**. Keep the Site URL and existing Vercel redirects. Do not use a wildcard for previews.
- Keep `https://pata-fix.vercel.app/` deployed. Its existing app shortcut remains on Vercel; install again from the new Pages URL to switch.
- Confirm that the install buttons work, the manifest, worker and icons return 200 with the expected content types, and repository-only files such as `/supabase/config.toml` and `/.env` return 404. Test authenticated screens without sending a payment.

The build copies only the app shell and its branded icons. The service worker fetches navigations from the network and does not store app or API responses. Offline use is not supported.
