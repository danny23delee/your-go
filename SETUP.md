# Your Go: setup

Menu names may differ slightly from what you see on screen.

## 1. Supabase (logins and data)
1. Create a new project at supabase.com. Pick an EU region.
2. Open **SQL Editor**, paste all of `schema.sql`, press **Run**. Run it once only.
3. Under **Authentication > Sign In / Providers > Email**, turn off **Confirm email**.
4. Copy the **Project URL** and the **publishable** (or `anon`) key from the project's API settings.
   Never use the `secret` or `service_role` key in this app.

## 2. Cloudflare (videos)
1. At dash.cloudflare.com, open **R2** and create a bucket called `yourgo`. Leave public access off.
2. Open **Workers**, create a Worker called `yourgo` from the Hello World template, and deploy it.
3. Choose **Edit code**, replace everything with `worker.js`, and deploy again.
4. In the Worker's **Settings**, add an R2 bucket binding named `BUCKET`, pointing at `yourgo`.
5. In the same place, add these variables:

| Name | Type | Value |
|---|---|---|
| `SUPABASE_URL` | Text | Project URL, no trailing slash |
| `SUPABASE_KEY` | Text | Publishable key |
| `ALLOWED_ORIGIN` | Text | `https://YOURNAME.github.io` (no path, no trailing slash) |
| `SIGNING_SECRET` | Secret | A long random password. Don't share it or commit it |

6. Deploy, and copy the Worker's `https://….workers.dev` address.

## 3. GitHub Pages (the app)
1. Fill in the three `CONFIG` values at the top of `index.html`. These are all safe to be public.
2. Put `index.html` and `icon.png` in a new repo and turn on **Settings > Pages** for the main branch.

## 4. On each iPhone
1. Open the site in **Safari**, tap **Share**, then **Add to Home Screen**.
2. Open it from the home screen, and only then create an account. The home-screen app doesn't share Safari's sign-in.
3. Daniel creates the group and taps **Invite**. The others type in the invite code.

Once all three are in, turn off new sign-ups in Supabase's Authentication settings.

## Good to know
- Three random days a week (Monday to Sunday) are filming days, and the app keeps them secret until they arrive.
  To change how many, run `update groups set days_per_week = 2;` in the SQL Editor. It applies to weeks not drawn yet.
- There are no notifications yet, so check the app each morning.
- To test filming without waiting for a surprise day, run this in the SQL Editor once two people have joined, then reopen the app:
  `insert into plan select id, current_day(id) from groups on conflict do nothing;`
- A day runs 4am to 4am, Dublin time.
- Unposted clips are shown to the group automatically once the day ends.
- Forgotten password: there's no reset screen yet, so it has to be sorted from the Supabase dashboard.
- Clips are up to 60 seconds and vlogs up to 5 minutes. Change both in `CONFIG`.
