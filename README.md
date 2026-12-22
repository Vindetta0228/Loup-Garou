# La Nuit — multiplayer Werewolf (v2)

Mobile-first browser game in French, English and Spanish. Static site on GitHub Pages; Supabase database/RPC functions provide shared rooms and game state.

## Included
- Create/join private room using a 6-character code and nickname.
- No player accounts; each browser stores a random session token in localStorage.
- Supabase RPCs authenticate each player session using a SHA-256 token hash.
- Host starts a game; roles are assigned server-side.
- Role information is returned only to the requesting player's session.
- Werewolf pack target, Seer investigation, Guardian protection, Witch heal/poison, day discussion phase, village vote, eliminations and win check.
- Per-device FR / EN / ES interface.
- Selectable additional character cards.
- Optional server-managed bots: add/remove bots manually or fill the lobby to five total human players plus bots; bots receive roles and act automatically at night and during votes.

## Important scope and safety
This is a functional game foundation, not a fully audited commercial release. Cupid, Hunter, Thief, Elder and Little Girl are selectable/assigned but their special abilities are not fully implemented yet. Witch healing is a single save action; the witch UI allows it during the night. The game host manually advances phases. The database tables have RLS enabled and direct table access revoked; game operations go through SECURITY DEFINER RPCs. The RPCs validate a per-player random token, but the anon Supabase key is public by design. Before a public launch, have the SQL reviewed, add rate limits/room expiry, improve role-specific edge cases and test simultaneous actions with real groups. Never publish a Supabase `service_role` key.

## 1. Create Supabase project
1. Go to https://supabase.com and create a free project.
2. Open **SQL Editor → New query**.
3. Paste all of `supabase-schema.sql` and click **Run**.
4. Open **Project Settings → API**.
5. Copy **Project URL** and the **anon / publishable public key**.
6. Open `config.js` and replace the two placeholder values. Do not use the `service_role` secret.

## 2. Publish on GitHub Pages
1. Sign in at https://github.com.
2. Click the **+** button (top right) → **New repository**.
3. Repository name: `la-nuit-loup-garou`. Set it to **Public** (required for free GitHub Pages on a free personal account in the usual setup).
4. Click **Create repository**.
5. On the repository page, choose **Add file → Upload files**.
6. Extract the downloaded ZIP on your computer. Drag the six files from the extracted folder into GitHub: `index.html`, `style.css`, `app.js`, `config.js`, `supabase-schema.sql`, `README.md`. Upload the files themselves, not the enclosing folder.
7. Click **Commit changes**.
8. Open **Settings → Pages** in the repository.
9. Under **Build and deployment**, choose **Deploy from a branch**. Branch: `main`; folder: `/ (root)`. Click **Save**.
10. Wait a minute or two. GitHub displays the website URL on the Pages screen, usually `https://YOUR-USERNAME.github.io/la-nuit-loup-garou/`.
11. Open that URL on your phone and share it with friends.

## 3. Start a game
- One player creates a room and sends the 6-character room code to friends.
- Friends open the same website, choose Join, enter a nickname and the code.
- At least five players are required. The host starts the game.
- Each player sees their own role. The host advances night → day → vote → next night.
- Each phone can independently switch language.

## 4. Add bots to an existing Supabase project
If you already ran the original `supabase-schema.sql`, run `supabase-bots-migration.sql` once in Supabase **SQL Editor → New query**. This adds the `is_bot` column and the secure `ln_set_bots` RPC, and updates state/phase resolution so bots can play. Do not rerun the original schema on an existing game database: it drops and recreates the game tables.

In the lobby, only the host sees the bot controls:
- **Add a bot** adds one bot.
- **Remove a bot** removes one bot.
- **Fill to 5** adds enough bots to bring the total number of participants to five (including humans).
Bots are shown with a BOT label. They choose night actions and votes automatically when the host advances the phase. Day discussion remains for the humans.

## 5. Updating the website
When you change a file, open the repository on GitHub, click the file, click the pencil icon, make the change, then **Commit changes**. For larger updates use **Add file → Upload files** and upload the replacement files. GitHub Pages republishes automatically after the commit.
