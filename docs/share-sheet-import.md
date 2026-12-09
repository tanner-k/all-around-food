# Share-sheet import

Send a recipe to the import queue straight from Instagram, TikTok or Safari with
one tap, instead of copying the link and pasting it into the app.

```
Instagram → Share → "Save to All Around Food"
   → Supabase enqueue_shared_import (token-checked, skips repeats)
   → parse_jobs → Mac worker → draft → review in the app
```

Nothing changes after the queue: the worker, Jev parsing, draft publication and
review flow are the same as for a pasted link. Drafts reach a device through
account sync, so the device you review on must be signed in.

## What the function does

`public.enqueue_shared_import(p_token, p_url)` (migration `0009_share_sheet_import.sql`):

- accepts the public anon key plus a personal share token, so the Shortcut needs
  no Supabase sign-in and no service-role key leaves the worker;
- finds the first link in whatever was shared (a bare URL or a caption with a link);
- normalizes it: Instagram posts, reels and `m.` links collapse to their post code,
  and TikTok links drop tracking parameters;
- skips a link that was shared before, is already queued, or is already a recipe
  or draft in the library;
- lets a failed import be retried by sharing it again;
- queues at most 50 new links per rolling 24 hours.

It returns JSON:

| `status`       | Meaning                                                    |
| -------------- | ---------------------------------------------------------- |
| `queued`       | New link, a job was added (`id`, `kind`)                   |
| `already_seen` | Shared or imported before; nothing was added (`id`)        |
| `daily_limit`  | 50 new links in the last 24 hours; try again later         |

A wrong or revoked token is an HTTP error (`invalid share token`), as is shared
text with no link in it.

To import something it already saw (for example a draft you rejected), paste the
link in the app's Import screen; that path does not check for repeats.

## One-time setup

1. **Apply the migration.** Follow `supabase/README.md` for the hosted project:
   take a backup, confirm the history ends at `0008`, then apply only
   `0009_share_sheet_import.sql`. It adds two `app_private` tables and three
   functions, and changes no existing table or function.
2. **Issue a token** in the SQL editor, as the database administrator:

   ```sql
   select app_private.issue_share_token('iPhone shortcut');
   ```

   Copy the value now. Only its hash is stored, so it cannot be shown again.
3. **Note your project URL and anon key** (Project Settings → API). The anon key is
   the same public key the PWA already ships.

## Build the Shortcut (iPhone or iPad)

1. In **Shortcuts**, tap **+** and name it **Save to All Around Food**.
2. Open the shortcut's details (ⓘ), turn on **Show in Share Sheet**, and set it to
   receive **URLs** and **Text**.
3. Add **Get Contents of URL**:
   - URL: `https://<project-ref>.supabase.co/rest/v1/rpc/enqueue_shared_import`
   - Method: **POST**
   - Headers: `apikey` = your anon key, `Content-Type` = `application/json`
   - Request Body: **JSON**, with two **Text** fields:
     `p_token` = your share token, `p_url` = **Shortcut Input**
4. Add **Get Dictionary Value**: get **Value** for key `status` in **Contents of URL**.
5. Add **Show Notification** with the text `All Around Food: ` followed by
   **Dictionary Value**.

From Instagram: tap **Share** on a post or reel, then **Share to…** (or **More**)
and pick **Save to All Around Food**. You should see `queued` or `already_seen`.

## Test from a terminal

```bash
curl -s "https://<project-ref>.supabase.co/rest/v1/rpc/enqueue_shared_import" \
  -H "apikey: $SUPABASE_ANON_KEY" -H "Content-Type: application/json" \
  -d '{"p_token":"<share-token>","p_url":"https://www.instagram.com/reel/<code>/"}'
```

## Other senders

Anything that can make an HTTPS POST can use the same endpoint, such as a
scheduled agent that walks a saved collection every day. Because repeats are
skipped, sending the whole collection each time is safe. Give each sender its own
token so you can revoke it alone.

## Revoke a token

```sql
update app_private.share_tokens set revoked_at = now() where label = 'iPhone shortcut';
```

## Tests

`supabase/tests/share_sheet_import.sql` covers link normalization, token checks,
repeat skipping (including library recipes from before this migration), retry
after a failed import, worker claiming, the daily cap and that `anon` cannot read
tokens. Run it like the other SQL tests, on a disposable database named
`aaf_sync_task1` with migrations `0001`–`0009` applied:

```bash
AAF_TEST_DISPOSABLE_PROJECT=YES AAF_TEST_OWNER_ID=<uuid> \
  psql "$DISPOSABLE_DB_URL" -v ON_ERROR_STOP=1 -f supabase/tests/share_sheet_import.sql
```
