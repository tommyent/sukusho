# Set up sharing in your browser

Sukusho shares files through a Worker in your own Cloudflare account. GitHub or GitLab keeps your copy of the sharing software.

## Before you start

- **Cloudflare account with R2 turned on.** R2 stores your files. Open its overview and complete checkout if Cloudflare asks you to activate storage. R2 Standard includes 10 GB-month of storage each month, plus allowances for reads and writes. Usage above those allowances can incur charges. [Create a Cloudflare account](https://dash.cloudflare.com/sign-up/workers-and-pages) · [Check R2](https://dash.cloudflare.com/?to=/:account/r2/overview) · [R2 pricing and free allowances](https://developers.cloudflare.com/r2/pricing/)
- **GitHub or GitLab account.** You need permission to create a private repository where Cloudflare will put the sharing software. [Create a GitHub account](https://github.com/signup) · [Create a GitLab account](https://gitlab.com/users/sign_up)

## Set up your Worker

1. In Sukusho, open **Settings → Cloud** and click **Copy Upload Token**. Keep Settings open.
2. Click **Open Cloudflare Setup** and sign in to Cloudflare. Choose your GitHub or GitLab account.
   Tick **Create private Git repository**. The box starts unticked.
   Give the project a recognizable name. Choose **Create new** for both the D1 database and R2 bucket. D1 keeps information about your shares and R2 holds the files. [Open the deployment form](https://deploy.workers.cloudflare.com/?url=https://github.com/tommyent/sukusho-worker)
3. Paste the token into **UPLOAD_TOKEN**. It is the only secret required for basic sharing. Keep the default build and deploy commands, click **Deploy** and wait for the build to finish.

   - If clicking **Deploy** does nothing, check the browser console for “Your GitHub authorization has expired”. If you see that message, reinstall the Cloudflare GitHub app and click **Deploy** again. [Cloudflare’s reinstall instructions](https://developers.cloudflare.com/pages/configuration/git-integration/github-integration/#reinstall-the-cloudflare-github-app)
   - If the first build fails on a commit named `Uploading template`, you can ignore that failure. It’s Cloudflare’s placeholder. The next build deploys your Worker.

4. Copy the live Worker address ending in `workers.dev`. Back in Sukusho, paste it into **Worker address** and click **Verify Connection**. Once it says **Connected**, share a test screenshot and open its link.

## Lost the page?

- Find your Worker and its live address in [Workers & Pages](https://dash.cloudflare.com/?to=/:account/workers-and-pages).
- On GitHub, look for the [Cloudflare Workers and Pages app](https://github.com/apps/cloudflare-workers-and-pages). You can review which repositories it can access under [installed GitHub Apps](https://github.com/settings/installations).
- On GitLab, look for **Cloudflare Workers** or **Cloudflare Pages** in your [authorized applications](https://gitlab.com/-/profile/applications).

## Set up from Terminal

With R2 enabled, copy the upload token from **Settings → Cloud**. In Terminal, clone the Worker and deploy it to your Cloudflare account.

```bash
git clone https://github.com/tommyent/sukusho-worker.git
cd sukusho-worker
pnpm install
npx wrangler secret put UPLOAD_TOKEN   # paste the token from Sukusho
pnpm run deploy
```

The deploy provisions the R2 bucket and D1 database. Paste the live Worker address into **Settings → Cloud** and click **Verify Connection**.

Galleries need Worker 2.0.0 or later. Summaries and translated captions need 2.1.0 or later. Settings → Cloud shows when a newer Worker is available. For updates, optional settings and the API, see the [Worker README](https://github.com/tommyent/sukusho-worker#readme).
