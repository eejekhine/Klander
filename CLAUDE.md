# Klander: rules for Claude Code

Read STATUS.md at the start of every session. When I say "wrap up", update STATUS.md (what changed, what's broken, next tasks) before finishing.

## Commands
- Install: `npm install` (Node 20+). Needs `.env` with VITE_SUPABASE_URL and VITE_SUPABASE_PUBLISHABLE_KEY.
- Run: `npm run dev` (http://localhost:5173; the Network URL works on my iPhone on the same Wi-Fi)
- Build: `npm run build`, preview: `npm run preview`
- Test: no test script in package.json yet. Run date/repeat logic tests with `TZ=Europe/London`. Smoke-test the built app with Playwright against `vite preview --port 4173` and a mocked Supabase.
- Release app: commit, then I run `git push`. Vercel auto-deploys to klander.vercel.app.
- Release a function: `supabase functions deploy <name> --project-ref davompbqkwiiiecfuthx --no-verify-jwt`
- Database changes: write a SQL migration and show it to me before applying it to project davompbqkwiiiecfuthx.

## Conventions
- Plain JavaScript and React function components in `src/`; TypeScript (Deno) only in `supabase/functions/`.
- One feature = one `src/components/<Name>Sheet.jsx` built on `Sheet.jsx`; logic goes in `src/lib/`; styles in `src/styles/app.css` using the theme CSS variables.
- Minimal UI, plain-English UK copy, no jargon. Update `src/lib/help.js` when a feature changes.
- Every new table gets RLS. Cross-user reads go through SECURITY DEFINER RPCs that apply privacy levels (friends/close/busy/private) and blocks.
- Repeating events use floating local time (Europe/London), never UTC maths.
- Commit messages: one short plain sentence, e.g. "Smart add: read photos more carefully".
- Test before telling me something works. Say plainly what wasn't tested.

## Hard rules
- This repo is public. Never commit secrets, API keys, user or account IDs, or my employer's name. Use Supabase function secrets for those. My name and email are fine.
- Ask before deleting data, dropping/altering tables, or running any destructive SQL (DELETE, DROP, TRUNCATE, UPDATE without WHERE).
- Never send emails or messages to real users.
- I add API keys and secrets myself. Never ask for or print the Gemini key, service-role key, Google client secret or any secret value. Refer to them by name only.
- Keep secrets server-side: the client only ever gets the publishable key.
- Edge Functions stay `verify_jwt = false` and must check auth themselves.
- Don't build two-way Apple sync or anything that needs my Apple password.
- Don't host anything on Oracle (Oracle Academy is non-commercial only).
- Don't touch the `schedule` or `flow-sync` functions, gym_* tables or private.flow_sync without asking: they belong to other projects.
- Don't push to GitHub unless I ask.
