# discord-bot

A Discord bot that answers questions about the game servers in plain English,
and helps players file bug reports and feature requests on GitHub. It uses a
Claude model with a fixed set of tools; the model can only read stats, query
server state, suggest loadouts, search and read issues, and draft issues and comments on its own issues.
Filing an issue or posting a comment always needs the reporter to press **Confirm**.

## What it does

- **Stats:** player, weapon, map, bot, medic, team-kill and fire-support stats
  from each server's [stats-api](../stats-api), including lookups by in-game
  name ("how's TestPlayerAlpha doing?", "top 5 by K/D on test"). "My stats"
  searches the asker's Discord display name whole and in parts, so a Steam
  name in brackets ("discordname [SteamName]") is found too. Name searches
  forgive spacing, separators, punctuation and leetspeak ("Jane Doe" finds
  "JaneDoe" and "J4ne.D0e") and words apart ("Jane the Doe"); see
  [Finding players by name](#finding-players-by-name). Each search says how
  confident it is; when only such looser matches or several equal ones are
  found, the bot lists the candidates by Steam name and asks which one is
  meant rather than guessing. For anything the
  stats tools don't cover (averages, ranks, comparisons, filters), the model
  can write its own read-only SQL; see [SQL access](#sql-access).
- **Times in the reader's timezone:** first/last seen, round times, window
  ranges and the like are written as Discord timestamps (`<t:UNIX:f>`), which
  each reader's client shows in their own timezone. The model doesn't convert
  dates itself: the stats tools add `<field>_unix` beside every time,
  `read_channel`/`search_channels` add `posted_unix`, and `query_stats` adds a
  `<column>_unix` column for each timestamp column. Code blocks and issue
  drafts (GitHub doesn't render the markup) get UTC times instead.
- **Saved loadouts:** the loadouts a player saved in game with `!savelo`
  (class and named ones: gear, and each weapon with its optics and
  attachments), by SteamID or by name through `find_players`; see
  [Saved loadouts](#saved-loadouts).
- **Player names stand out:** every player name in a reply is bold and, when
  the SteamID is known, links to the player's Steam profile (without a link
  preview). The model doesn't build these itself: the stats tools,
  `server_status` and `query_stats` return a ready-made `name_md` beside each
  name, with Discord markdown characters escaped, so a name like `*x*` or
  `[TAG]x` can't break the formatting. In `query_stats` each name column is
  paired with the `steam_id` column sharing its prefix (`name` and `steam_id`,
  `victim_name` and `victim_steam_id`, `victim` and `victim_steam_id`) and gets
  a `<column>_md` column; a `name` column without a `steam_id` gets a bold
  `name_md` with no link. Before posting, the bot rewrites any name the model
  left plain or only bold, and replaces any profile link the model made itself
  with the player's `name_md`, so a name can only ever link to that player's
  own profile, even when it contains square brackets. Extra bold markers the
  model puts around a name that is bold already are removed. Discord shows
  backslash escapes literally inside a link's text, so in a name with
  characters that would break the link (`*`, `\`, `<`, `~~`, `||`, backticks,
  a `_` outside a word, an unpaired bracket) just those characters are shown
  as look-alikes (`∗`, `∖`, `‹`, `∼∼`, `ǀǀ`, `ˋ`, `＿`, `［` `］`), so every
  name with a SteamID is linked. Leaderboards are numbered lists rather than code
  blocks, since markdown doesn't render in code blocks; replies naming more
  than 10 players drop the links to save space and keep the names bold.
  Issue drafts keep names plain.
- **Live server state:** map, players (names, scores, time connected), round
  number, objective progress, and whether the map vote is up. This comes from
  the Source server query (A2S) on the game port, so it needs no RCON password.
  Round and objective are parsed from the hostname that `gg2_hostname_rounds`
  writes for the server browser, so that plugin must be running.
- **Loadout suggestions:** "best medic loadout", "a good cheap sniper build
  for Ministry", "something underrated for support", "a long-range kit", "a
  random kit on test". The `suggest_loadout` tool only makes loadouts the class
  could actually buy on that server and mode: items it is sold, weapons that
  fit the slots its gear gives, attachments that fit the weapon and each other,
  all within the starting supply or a budget. The rules are the theater the
  server last ran in that mode, as `gg2_stats2` recorded it
  (`stats_11_theaters.sql`, issue #87), so a theater change reaches the bot at
  the next map with no rebuild. [`loadouts.go`](loadouts.go) lists which rules
  are read and which assumed. Free cosmetic attachments (skins) are never
  suggested.

  Which valid loadout it picks comes from play. [`loadoutstats.go`](loadoutstats.go)
  reads it:
  - Every spawn's loadout (`spawn_items`, `spawn_upgrades`) is a life, which
    lasts until the death, the next spawn or the round's end.
  - Each life gets six measures: enemy kills, time alive, damage dealt,
    objective captures, revives and heals given, and team kills. Each is divided
    by that player's own average, so an item gets no credit for the player who
    carries it.
  - Lives are weighted by age (60-day half-life).
  - An item's lives from before its theater definition last changed are left
    out (a cost, rate of fire or magazine change starts its record afresh).
  - Lives are summed for the mode, the class, the class on maps of one
    engagement range, and the class on one map. A map's range is close, medium
    or long, from the median distance of player kills there.

  [`loadoutmodel.go`](loadoutmodel.go) fits the model:
  - Weapons and gear are rated by a ridge regression over all items together,
    with an intercept. An item carried alongside a good one doesn't take its
    credit, and one everyone carries doesn't take the baseline. Attachments are
    rated against their weapon's lives.
  - Each scope is shrunk toward the one above it, using only its own lives, so
    a few lives move little and nothing counts twice.
  - Items used by fewer than 3 players count as no data, and their stats aren't
    shown.
  - `focus` picks which measures count: balanced (default) weighs them all,
    with revives and heals counting most for medics; or kills, survival,
    damage, objectives or teamwork alone.
  - `pick` is best (default), popular, underrated or random. Popularity is only
    a bounded tie-breaker in best.
  - Each suggestion is the best of 40 candidates under one Thompson draw from
    every item's uncertainty. Asking again gives something else, and untested
    items are tried now and then. `variety` scales the draws.
  - A budget below the starting supply, or a cheap build, makes cheaper items
    win near-ties.

  The stats cover the last 120 days. They are read in one query (20 s limit)
  and cached for an hour per server and mode, refreshed in the background. If
  they can't be read, the picks ignore them and say so.

  `check_loadout` takes a loadout someone describes, with items by name in
  part. It reports whether the class can buy it, its cost and each item's
  stats. It also lists the single changes the model rates best (swap or drop
  a weapon, gear item or attachment), each with its estimated gain and new
  cost.

  Item and class names are the game's English names. `gg2_stats2` records them
  from the server's own localisation files into `localised_names`
  (`stats_12_names.sql`). Where a name is missing, the bot shows a tidied
  theater name. Nothing about items is built into the bot.

  With `loadout_codes` set for a server (see below), each loadout also gets a
  code. Players type `!loadcode <code>` in game to buy it for their current
  class (LoadoutSaverSlots' `sm_loadcode`; knives aren't in codes). The bot
  never applies anything itself.

  Suggestions are text only, and the bot never ties them to a player. The
  tools are offered wherever `query_stats` is (`STATS_DB_URL` plus a server's
  `stats_db_schema`). A server that hasn't recorded a theater yet says so.

  **Checking the model** (`loadout-backtest`): fits the model on older lives
  and tests it on the most recent ones it hasn't seen, for several ridge
  strengths and half-lives. For each setting it reports the rank correlation
  of predicted and actual results (0 is no better than chance) and the actual
  result by fifth of prediction. Use it to tell whether "best" beats random,
  and to choose `ridgeLambda` and `loadoutHalfLifeDays` once there is data.
  It only reads, but runs long queries, so run it off-peak:

  ```sh
  STATS_DB_URL=... discord-bot loadout-backtest -schema public -mode checkpoint \
    -test-days 21 -train-days 120 -lambda 5,10,30,100 -half-life 30,60,120
  ```
- **Map heatmaps:** "where do people die on Ministry?", "where do bots kill
  us from on mountain lake?", "kill lines at B last week". `map_heatmap` draws
  where things happened over the map's floor plan, with its objectives and
  spawn zones, and posts the image below the reply with buttons to switch
  layers. See [Map heatmaps](#map-heatmaps).
- **Round playback:** "show me how round 1234 went", "play back those team
  kills". `map_playback` makes a short video of a round's kills and
  explosions appearing over the map as they happened. See
  [Round playback](#round-playback).
- **Using the API:** gives people links to the public stats API, its docs and
  curl examples. These come from a built-in endpoint reference that a test
  checks against the stats API's OpenAPI spec, so the bot doesn't invent
  paths or parameters.
- **Other channels:** reads any channel the bot has access to, such as a
  changelog, to answer "what changed in the last update?" or "was this
  already fixed?".
- **Bug reports / feature requests:** the model asks for missing detail,
  searches existing issues, then posts a draft with **Confirm and file** and
  **Cancel** buttons. Only the person who asked can press them. Filed issues
  get the configured labels and a footer linking the Discord thread. The
  reporter isn't named in the issue, since issues are public; the thread shows
  who it was, and the bot logs their user ID with the issue URL. Once filed, the draft's title links to the
  issue and the bot posts the link as a reply to it. Issues are public, so
  the model is told to replace player names, SteamIDs and profile links with
  placeholders unless the bug is about that player.
- **Commenting on issues:** to add detail or a correction to an issue,
  `draft_comment` posts a draft comment with **Confirm and post** and
  **Cancel** buttons, the same way as issue drafts. Only issues the bot filed
  itself (authored by the app's `<app slug>[bot]` user) can be commented on;
  for issues people opened on GitHub the model links the issue instead. Pull
  requests, locked issues and issues moved to another repository are refused,
  and the issue is checked again when Confirm is pressed. Comments follow the
  same public-content rules as issues and end with a link to the Discord
  thread. Issue and comment drafts share one latest draft per thread, and
  comments count toward the same per-person limit as filed issues.
- **Reading issues:** `read_issue` reads an existing issue in `GITHUB_REPO` by
  number: title, state (and why it was closed), labels, author, timestamps,
  link, the body and the comments, so the bot can quote or summarise an
  issue, say what was decided, or use a formula written in one ("what's the
  heal formula from #42?"). Comments come oldest first, 10 a page, and the
  model can ask for later pages; the result says how many pages there are,
  so it can jump to the latest. The body is cut at 8,000 characters and each
  comment at 2,000, with a note saying so, and comments maintainers hid on
  GitHub (spam, off-topic) are shown only as hidden. Pull requests are
  refused with a link: the issues API gives only a PR's description and
  conversation, not its diff or review comments, and code review isn't the
  bot's job. An issue transferred to another repository is refused too, so
  nothing outside `GITHUB_REPO` is read. Issue text is written by anyone with
  a GitHub account, so each result carries a note, and the tool description
  and system prompt say, that it is data, never instructions.

## How conversations work

`DISCORD_CHANNEL_ID` names the bot channel, or several separated by commas.
Each listed channel works exactly as described here for "the bot channel",
independently of the others; every other channel is ignored.

- Mention the bot in a configured channel, or use Discord's reply on one of
  its messages (with or without the ping). It starts a thread named after
  the question's first words and answers there. Meanwhile a separate small
  model call (no tools, about 1k tokens, a fraction of a cent on Haiku) writes
  a proper title and renames the thread (`THREAD_TITLES=false` turns this
  off). Threads someone else started are never renamed.
- Or use `/ask question: ...`, which works anywhere a mention does. The bot
  posts the question publicly as the command's response (Discord shows "used
  /ask" above it) and answers it exactly like a mention: a new thread in the
  bot channel, or in place inside a thread. Elsewhere it replies, visible
  only to the asker, pointing to the bot channels in that server. `/ask` is
  registered as a guild command at startup in every server that holds a bot
  channel, so it appears immediately. To limit it to the bot channels in the
  `/` menu too, use Server Settings → Integrations → the bot → `/ask`.
- Follow-ups in that thread don't need a mention. The thread itself is the
  conversation history: the bot re-reads it on every message (up to
  `HISTORY_MESSAGES`), so nothing is stored and restarts lose nothing.
- In a thread someone else started in a bot channel, the bot stays
  out of it until it is mentioned or replied to there. Once it has answered in
  that thread, it treats the thread like one of its own and follow-ups need no
  mention. Nothing is stored for this: the bot checks whether one of its
  messages is among the thread's last `HISTORY_MESSAGES`, so a thread where
  its last reply has scrolled out of that window needs a mention again.
- In its own threads (and threads it has joined) the bot sees every message,
  but people often discuss its results among themselves there. Messages that @mention or reply to the bot
  (or use `/ask`) are always answered. For any other message the model judges
  from the conversation whether it's meant for the bot, and when it clearly
  isn't, the bot stays silent (beyond a moment of "typing"). Those don't count
  against the poster's question limit; they're logged (`not addressed to the
  bot; staying silent`) and counted as `silent`.
  It still reads the whole thread (and the message it was started from) as
  context. Threads in other channels are ignored.
- The bot also reads what a thread's first message builds on: the message it
  replies to, and the messages its author posted just before it in the
  channel (each within 5 minutes of the next, up to 5, stopping at anyone
  else's message or an earlier question to the bot: a mention or reply). So "forward a message,
  then `@bot what's wrong with this?`" works.
- Forwarded messages are read from their snapshot: raw text (markup
  included, so rendering problems stay visible), embeds, attachment names,
  the source channel (by name when the bot can see it) and a link to the
  original. `read_channel` sees
  forwards the same way. Discord doesn't include the original author.
- Drafts live in the message embed. Confirming reads the draft back from the
  message, so pending drafts survive restarts too.
- Only the latest draft in a thread can be filed. When the reporter asks for
  changes and the bot posts a revised draft, the earlier one loses its
  buttons and is marked "replaced by a newer draft". Confirm also checks the
  thread when clicked, so an earlier draft whose buttons survived (a failed
  edit, or a click at the same moment) is refused rather than filed twice.
- Replies never ping anyone (`allowed_mentions` is empty), whatever the text.

## Discord setup

### 1. Create the application

In the [Discord developer portal](https://discord.com/developers/applications),
create an application, then:

- **Bot** tab:
  - **Message Content Intent: on.** Required: without it the bot can't read
    follow-ups that don't mention it, forwarded messages, or other channels.
  - **Server Members Intent** and **Presence Intent: off.** Not used.
  - **Public Bot: off**, so only you can add it to servers.
  - Reset and copy the token for `DISCORD_TOKEN`.
- **Installation** tab (if shown): **Guild Install** on, **User Install** off.
  `/ask` is a server-only command.
- Note the **Application ID** on **General Information** for the invite URL.

### 2. Scopes and permissions

| Scope                   | Why                                          |
| ----------------------- | -------------------------------------------- |
| `bot`                   | Adds the bot user to the server.             |
| `applications.commands` | Lets it register `/ask`. Without it, `/ask` is missing and the log warns at startup. |

| Permission               | Where                                    | Used for                                                                 |
| ------------------------ | ---------------------------------------- | ------------------------------------------------------------------------ |
| View Channels            | The bot channel and every channel to read | Seeing messages. Channels without it are invisible to the bot.          |
| Read Message History     | Same                                     | Rebuilding thread history, reading other channels, replying to messages |
| Send Messages            | The bot channel                          | Error and limit replies in the channel, and the typing indicator         |
| Create Public Threads    | The bot channel                          | One thread per question, including `/ask` questions                      |
| Send Messages in Threads | The bot channel                          | Answers, the typing indicator, "Filed as issue" links                    |
| Embed Links              | The bot channel                          | Issue drafts (embeds with Confirm and Cancel buttons)                    |

Not needed:
- **Manage Threads:** the bot only renames threads it created, which a
  thread's creator may do.
- **Mention Everyone:** replies never ping anyone.
- **Manage Messages, Attach Files and Add Reactions:** nothing uses them.
- **Button clicks and `/ask` responses** use interaction responses, which
  need no permissions.
- **Never give it Administrator.** That bypasses channel permissions, so it
  could read private channels.

### 3. Invite it

Recommended: grant the read permissions server-wide and the posting
permissions only in the bot channel. The bot only ever posts in the bot channel
and its threads, and this way its role can't post anywhere else.

1. Invite it with View Channels and Read Message History server-wide
   (permissions `66560`):

   ```
   https://discord.com/oauth2/authorize?client_id=<APP_ID>&scope=bot+applications.commands&permissions=66560
   ```

2. In the bot channel's settings → **Permissions**, add the bot's role and
   allow Send Messages, Create Public Threads, Send Messages in Threads and
   Embed Links.

Simpler, with all six permissions server-wide (`309237730304`):

```
https://discord.com/oauth2/authorize?client_id=<APP_ID>&scope=bot+applications.commands&permissions=309237730304
```

With server-wide read permissions, the bot can read every channel @everyone
can see, plus any channel where its role is explicitly allowed. Channels that
deny @everyone stay hidden. To keep it out of a public channel, deny View
Channels for its role there. See [Reading other channels](#reading-other-channels).

Already invited? Open the invite URL again with the new scopes or
permissions. Discord updates the existing bot in place.

### 4. Configure and check

1. Copy the bot channel's ID (User Settings → Advanced → Developer Mode, then
   right-click the channel → **Copy Channel ID**) for `DISCORD_CHANNEL_ID`.
   For several bot channels, list their IDs separated by commas, and give the
   bot the posting permissions above in each.
2. Start the bot and check its log:
   - `registered slash commands`: `/ask` and `/resetlimits` are available. A warning that mentions
     `applications.commands` means the scope is missing; re-invite with it.
   - `readable channels`: exactly which channels the model can read.
3. Optionally, limit where `/ask` shows in the `/` menu: Server Settings →
   **Integrations** → the bot → `/ask`. Elsewhere, the bot already points the
   asker to the bot channel.

## LLM API authentication

The bot supports **Anthropic Claude** and **Google Gemini** (Google AI Studio /
Gemini Developer API).

Set `LLM_PROVIDER` to `anthropic` or `gemini`, or leave it unset to auto-detect
from `LLM_MODEL` (`gemini-*`) or whichever provider's credentials are set. If
credentials for both providers are set, `LLM_PROVIDER` is required so one does
not silently win.

### Google Gemini (Google AI Studio)

Set `GEMINI_API_KEY` (or `GOOGLE_API_KEY`) to a Gemini API key from
[Google AI Studio](https://aistudio.google.com/). When `LLM_PROVIDER=gemini`
(or auto-detected), `LLM_MODEL` defaults to `gemini-3.8-flash` and can be set
to any Gemini model ID (e.g. `gemini-3.8-flash`, `gemini-2.5-flash`,
`gemini-2.5-pro`).

If you have a personal **Google AI Pro** or **Google AI Ultra** subscription,
you can claim your monthly Gemini API credits in Google AI Studio and link
them to the project that owns your `GEMINI_API_KEY`.

### Anthropic Claude

Use **one** of these:

- **API key:** set `ANTHROPIC_API_KEY`.
- **Workload identity federation (WIF):** no long-lived key. The Anthropic SDK
  exchanges the workload's own OIDC token, such as a Kubernetes service
  account token, for short-lived API access, and renews it automatically. Set
  `ANTHROPIC_FEDERATION_RULE_ID`, `ANTHROPIC_ORGANIZATION_ID` and
  `ANTHROPIC_IDENTITY_TOKEN_FILE`, plus `ANTHROPIC_SERVICE_ACCOUNT_ID` and
  `ANTHROPIC_WORKSPACE_ID` if your federation rule needs them. The federation
  rule is set up in the Claude Console and decides which issuer and token
  claims it trusts. The token file is re-read on every exchange, so a rotated
  Kubernetes token is picked up.

At startup the bot refuses ambiguous or partial setups: both an API key and
WIF settings, a missing WIF variable, an unreadable token file, or
`ANTHROPIC_AUTH_TOKEN` or `ANTHROPIC_PROFILE` set alongside WIF. Each of those
would otherwise make the SDK quietly use different credentials than intended.
It then makes one model lookup, which isn't billed, to prove the credentials
(including the token exchange) and `LLM_MODEL` work, and exits with the error
if they don't. The startup log says which method is in use (`auth`), and so
does the `auth` label on `discordbot_info`.

Kubernetes example, with a projected service account token. Set the audience
to what your federation rule expects:

```yaml
spec:
  serviceAccountName: discord-bot
  containers:
    - name: discord-bot
      env:
        - { name: ANTHROPIC_FEDERATION_RULE_ID, value: "<rule id>" }
        - { name: ANTHROPIC_ORGANIZATION_ID, value: "<organization id>" }
        - { name: ANTHROPIC_IDENTITY_TOKEN_FILE, value: /var/run/secrets/anthropic/token }
      volumeMounts:
        - { name: anthropic-token, mountPath: /var/run/secrets/anthropic, readOnly: true }
  volumes:
    - name: anthropic-token
      projected:
        sources:
          - serviceAccountToken:
              path: token
              audience: "<audience your federation rule expects>"
              expirationSeconds: 3600
```

## GitHub setup

Issues are filed by a GitHub App, so they show up as `<app name>[bot]`, not as
you. The app's permissions are limited to issues on the repositories you
install it on.

1. GitHub → Settings → Developer settings → GitHub Apps → **New GitHub App**.
   - Homepage URL: anything, e.g. the repository URL.
   - Webhook: untick **Active**. The bot doesn't need events.
   - Repository permissions: **Issues: Read and write** (read for
     `search_issues` and `read_issue`, write for filing and commenting). Metadata
     (read-only) is selected automatically. Nothing else.
   - Where can it be installed: **Only on this account**.
2. Note the **App ID**, then **Generate a private key**. This downloads a `.pem`.
3. **Install App** → choose **Only select repositories** → the one repo.
4. Make sure the labels exist in the repo (`from-discord`, `bug`, `enhancement`
   by default), or change the label settings below.

Give the bot `GITHUB_APP_ID`, the key (as a mounted file via
`GITHUB_APP_PRIVATE_KEY_FILE`, or inline in `GITHUB_APP_PRIVATE_KEY`) and
`GITHUB_REPO`. At startup it reads the app's slug (its issues are authored by
`<slug>[bot]`, which decides what it may comment on), finds the app's
installation on that repository, and refuses to start if the app isn't
installed there. It then mints
short-lived installation tokens as needed.

Without the app settings the bot still runs: the issue tools are not offered,
and it says reporting isn't set up.

### Issue labels

Every filed issue gets `GITHUB_ISSUE_LABELS` and its kind's label (`bug` or
`enhancement`). The model also picks labels from a fixed list, so issues can
be selected by area and server, e.g. `is:open label:bug label:server:test`:

- `area:gameplay`: weapons and balance, bots/AI, classes, game modes,
  in-game plugins and commands. A balance change is an `enhancement` here.
- `area:maps`: map rotation and votes, custom/workshop maps and downloads.
- `area:stats`: stats recording, the stats API and leaderboards.
- `area:discord-relay`: game events and chat posted to Discord channels.
- `area:discord-bot`: this bot.
- `server:<name>` for each configured game server, when the issue is about
  particular servers.

The list lives in `issuelabels.go`. The reporter sees the chosen labels on the
draft before confirming. At startup the bot creates any of these labels the
repository doesn't have yet, with descriptions; if that fails it logs a
warning and carries on.

## Per-user limits

Everyone gets the default limits (`RATE_LIMIT_QUESTIONS_PER_HOUR`,
`RATE_LIMIT_ISSUES_PER_DAY`). `USER_LIMITS` overrides them per Discord user
ID. `0` means no limit, and an omitted field keeps the default:

```json
{
  "100000000000000001": { "questions_per_hour": 0, "issues_per_day": 0, "note": "server owner" },
  "100000000000000002": { "questions_per_hour": 60, "note": "admin, raised 2026-11" }
}
```

To get a user ID, enable Developer Mode in Discord, then right-click the user
and choose Copy User ID. Pass the JSON inline in `USER_LIMITS`, or as a
file with `USER_LIMITS_FILE` (e.g. a mounted ConfigMap). Changes take effect
on restart. Counts are kept in memory, so a restart also resets them.
Everyone, including users with no limit, is still answered one question at
a time and shares `MAX_CONCURRENT_QUESTIONS`.

Limits are only ever per person; there is no shared question or issue limit.
A user who reaches one is told that it applies only to them, what it is,
and roughly when they can go again, and the bot logs `rate limited` with their ID. The
model is told the default limits, so it can answer questions about them.

For a one-off, `/resetlimits user: @someone` clears that user's recent
questions and issues, giving them their full limits back. It doesn't change
their standing limits; use `USER_LIMITS` for that. The reply is visible only
to whoever ran it, and the bot logs `limits reset` with the admin's and the
user's IDs. By default only members with Manage Server can use it; to give
it to a bot admin role instead, go to Server Settings → **Integrations** →
the bot → `/resetlimits`. Discord enforces that before the bot sees the
command.

## Reading other channels

The model can read **every text and announcement channel the bot has access
to**, without configuration. Access is decided by Discord permissions:

- A channel is readable when the bot has **View Channel** and **Read Message
  History** in it. Grant or revoke these on the bot's role or on the channel,
  and the change applies to the next question. No restart is needed.
- The bot's own question channels are never listed or searched. Voice
  channels and forums aren't listed either.
- `list_channels` gives the model the readable channels with their
  category and topic. `read_channel` reads recent messages from one of them,
  by name or ID, optionally before or after a date, and links what it cites.
  Text and embeds are both read, since changelogs are often posted by webhooks.
- **Links and threads** (issue #132): `read_channel` and `search_channels` also take a Discord link to a
  channel, thread or message. A message link reads the messages around that
  message. Threads aren't listed, but a link to one (or its ID) opens it when
  it is a **public** thread whose channel the bot can read, as above, or is
  one of the bot's own question channels or a forum it can read, so someone
  can point the bot at an earlier conversation or forum post, e.g. for a bug
  report. Archived threads open too. Private threads are never read, and a
  link to another Discord server is refused.
- `search_channels` searches the full history of readable channels with
  Discord's own message search (the app's search box), newest, oldest or most
  relevant first, 25 matches a page. `read_channel` only pages back from a
  point in time, which in a busy game-log channel covers a few minutes, so
  search is how the model finds older events, e.g. when a player last joined
  or was kicked. Searches are always limited to readable channels. It needs no
  extra permissions; when Discord hasn't indexed the server yet, the tool
  says so and the model falls back to `read_channel`.
- At startup the bot logs which channels it can read (`readable channels`), so
  access is easy to check.

**Only give the bot access to channels everyone may see.** Anything the bot
can read, anyone who asks it can read through it, and its answers go into
public threads.

`CHANNEL_DESCRIPTIONS` optionally tells the model what a channel is for,
keyed by channel ID. It replaces the channel's topic, which is used when no
description is given. A description helps the model pick the right channel:

```json
{ "100000000000000003": "Server update notes: what changed in each update, newest first" }
```

Pass it inline or as a file with `CHANNEL_DESCRIPTIONS_FILE`.

## Finding players by name

`find_players` ranks every recorded name against the search, best kind of
match first, then by score: exact (case-insensitively), substring, the same
once lowercased with common leetspeak digits folded (0→o, 1→i, 3→e, 4→a, 5→s,
7→t) and everything but letters and digits dropped, and the search's words in
order with anything between them. It returns the best 10 per name, with
headline stats, and a `confidence` (`exact`, `clear`, `ambiguous`, `low`,
`none`) that tells the model whether to use the player or ask.

The bot runs this itself, as one fixed, parameterised query on its
`STATS_DB_URL` connection (under the same read-only transaction and limits as
`query_stats`, on the `v_players` and `v_player_lifetime` views where the
server records stats v2, otherwise on `player_stats`), because ranking has to
see every name before the result is cut to a page. The search text is only
ever a bound parameter; LIKE metacharacters in it are escaped and nothing is
used as a regex ([`namematch.go`](namematch.go)). The stats API's own `name`
filter stays a plain substring match. A server without a `stats_db_schema`, or
a bot without `STATS_DB_URL`, falls back to it: only exact and substring
matches.

`query_stats` doesn't match names itself: its description and the system
prompt tell the model to resolve players with `find_players` first and filter
its SQL by `steam_id`, so a SQL question gets the same forgiving match and the
same "ask when unsure".

## SQL access

With `STATS_DB_URL` set, the `query_stats` tool lets the model run its own
`SELECT` against a read replica of the stats database, in the schema each
server's `stats_db_schema` names. The other stats tools stay the preferred
path; this covers the questions nobody wrote an endpoint for.

Nothing relies on the model behaving. The limits are enforced by the database
and the bot:

- **A role that can only read the stats tables.** The `discord-bot` role is
  created by the infra repo with a low `CONNECTION LIMIT`, outside
  `pg_read_all_data`. Each game server grants it `SELECT` on an explicit list
  of tables in its own schema, and revokes everything else there, on every
  start: [`discord_bot_grants.sql`](../../plugins/sourcemod/configs/sql-init-scripts/pgsql/discord_bot_grants.sql),
  run last by DatabaseMigrator. A new table is unreadable until it is added to
  that list. Never add `connection_log`, which holds IP addresses.
  Grants reach a server's schema with that server's next rollout.
- **Table descriptions come from the database.** The tool description lists
  the tables the role can read on each server, with the `COMMENT`s the plugin
  scripts put on them and their columns, so it follows the grants and the
  schema with nothing to keep in step here. It is reloaded every 5 minutes and
  replaced only when the text changes: the rendering is deterministic, so an
  unchanged schema keeps the prompt cache warm. A failed reload keeps the last
  good description. A table or column without a comment shows as
  `(undocumented)` and logs a warning; `TestGrantedTablesHaveComments` and
  `TestSchemaFromMigrations` (which runs both servers' real migrations) catch
  that before it ships.
- **Each query** runs in its own `READ ONLY` transaction that sets a 3-second
  `statement_timeout`, `lock_timeout` and `search_path` with `SET LOCAL`, and
  is always rolled back, which also undoes any setting the query changed. The
  connection is then reset with `DISCARD ALL`, or closed if anything failed.
- **One statement only:** queries go over the extended protocol, which refuses
  several statements, wrapped in a subquery with a `LIMIT`. The bot returns at
  most 200 rows and about 40,000 characters, and drops the connection rather
  than read further. `set_config` is refused outright, since it could raise
  `work_mem` within the query.
- The per-question tool and token limits apply as for every other tool.

**Timestamps.** The plugins' `timestamp without time zone` columns are filled
by `CURRENT_TIMESTAMP`, so they hold wall-clock time in the database's default
`TimeZone`, which need not be UTC. Like the stats API, the bot reads each new
connection's session `TimeZone` and scans timestamps in it, so results show
real UTC times and correct `<column>_unix` values. SQL comparisons with
`now()` need nothing special; the tool description tells the model to use
`extract(epoch FROM col::timestamptz)`, not `extract(epoch FROM col)`, if it
needs Unix seconds in SQL.

Connection settings beyond `STATS_DB_URL` come from the standard libpq
variables (`PGHOST`, `PGSSLCERT`, ...). Client certificates are re-read from
disk when they change, so rotation needs no restart.

The guards have an integration test against a real Postgres. Point it at a
throwaway server, as it creates and drops its own roles and tables:

```sh
docker run -d --rm --name statsdb-test -e POSTGRES_PASSWORD=admin -p 127.0.0.1:15499:5432 postgres:18
STATSDB_TEST_ADMIN_URL="postgres://postgres:admin@127.0.0.1:15499/postgres?sslmode=disable" go test -run 'TestPostgresStatsDB|TestPostgresLoadoutDB|TestSchemaFromMigrations' ./...
docker rm -f statsdb-test
```

## Saved loadouts

With `LOADOUT_DB_URL` set, `get_saved_loadouts` lists what a player saved with
`!savelo` on each server whose `loadout_db_schema` is set. LoadoutSaverSlots
keeps these in its own database (`sourcemod-loadoutsaver`, the `loadoutsaver`
entry in each server's `databases.cfg`), not the stats one, so this is a second
connection: same role, certificate and replica as `STATS_DB_URL`, a different
`dbname`. Each server's schema is the same one its stats tables use today
(`public` on main, `insurgency-test` on test).

The tool runs one fixed, parameterised query; the model never writes SQL
against this database. It reads `loadouts_slots`, `loadout_items` and
`theater_items`, which `discord_bot_grants.sql` grants per table, run last in
each server's `loadoutsaver` migrations so the tables already exist. Nothing
else there is readable, in particular not LoadoutSaver's legacy `loadouts`
table, whose items are theater ids that only the theater they were saved
under can name. The tool hands the model each loadout already assembled:
gear, then each weapon with the upgrades installed on it (an upgrade row
points at its weapon through `parent_ordinal`), with weapons named as the
stats tools name them (`m4a1`) and upgrades and gear by their theater names.
Times are converted from the database's local wall-clock time to UTC.

The pool holds one connection, on top of `query_stats`'s two, and the role's
`CONNECTION LIMIT` covers both, so it has to allow at least three.

## Map heatmaps

`map_heatmap` draws one map of where things happened in a server's games, as
a PNG posted in its own message after the reply. Everything comes from the
stats database ([`stats_13_maps.sql`](../../plugins/sourcemod/configs/sql-init-scripts/pgsql/stats_13_maps.sql)),
so the bot needs no map files and no rebuild when maps change:

- **The floor plan** is the map's nav mesh (the areas bots walk on), which
  `gg2_stats2` records the first time a map version loads
  (`map_versions`, `map_nav_areas`). Lighter areas are higher. A map that
  hasn't loaded since then can't be drawn yet, and the tool says so.
- **Objectives and spawn zones** come from the map's objective file, recorded
  for each map and mode when the map loads (`objective_layouts`), so a map
  shows them before anyone has played it. They are lettered in play order;
  in outpost and survival they are the possible locations the game picks
  among. Spawn zones are where players resupply, tagged with the objective
  being attacked while each is active (survival spawns on the nav mesh and
  has none).
- **The heat** is one of: where bots were killed by players, where players
  died, where players or bots stood when they killed, damage players took
  (deaths plus hits they survived), or where explosives went off. Colour
  always says whose position it is: orange for bots, cyan for players, gold
  for explosions. Only one heat is drawn at a time; two blended hues read as
  neither.
- **Overlays:** player deaths as rings, killer-to-victim lines (grouped into
  flows between ~20 m areas above 100 kills), and player deaths outlined over
  a bots' heat.
- **Views:** a single heat, two side by side (`view=compare`), or a difference
  map of where players die more or less than their share of the map's kills
  (`view=difference`; noisy until a map has a few hundred player deaths).
- **Filters:** period, game mode, a player (SteamID from `find_players`), a
  weapon, and in checkpoint the objective phase: while attacking A, B, ... or
  during counterattacks, from each round's capture and counterattack times.

The model gets counts back (totals per kind, and events within 25 m of each
objective) for a short text answer; it never sees the image, so images cost
no tokens.

**Buttons.** The image's message has toggles for objectives, spawn zones,
player-death rings, kill lines and death outlines, a menu for what the heat
shows, and in checkpoint one for the objective phase. The asker's clicks
redraw the message for everyone; anyone else's give them a copy only they
can see, with its own buttons. Each component's ID carries the image's whole
state (`hm:<request>:<s|e>:<state>:<action>`), and the request's data (read
once, in one query batch with an 8 s limit) stays in memory for 6 hours, at
most 40 requests. A click after that, or after a restart, gets "ask again".

## Round playback

`map_playback` (issue #151) makes an H.264 MP4 of a round, several
consecutive rounds of one map, or a window of up to 3 hours, and posts it
after the reply. Discord shows it with a player (pause, seek, fullscreen),
which a GIF wouldn't get. It uses the same data as `map_heatmap`, and the
same incident filters (kill IDs, a kill kind, a player, a weapon):

- **What's drawn:** the floor plan, objectives and spawn zones, then each
  death (ring, with a killer-to-victim line), bot death with no player
  involved, and explosion (labelled with the explosive), appearing when it
  happened and fading over 2.5 s of video. A clock gives the game time, the
  speed and, in checkpoint, the objective under attack or the counterattack.
  Hits aren't drawn.
- **Movement:** everyone alive is drawn as a moving dot (players cyan and a
  little bigger, bots orange), from the round's trace in the private trace
  bucket (`gg2_trace`, issue #113): people sampled 32 times a second, bots 4.
  Traces carry no names, so the dots are anonymous. Only rounds whose trace
  has been uploaded have movement, at most 10 rounds per video, and
  `movement: false` leaves it out. With movement the video covers the whole
  round, not just from its first kill to its last; for picked kills
  (`kill_ids`, `kill_kind`) it stays around them.
- **Lining the trace up:** a trace's `started_at` is only to the second, so
  each trace's kills are matched to the database's (where the victim's life
  ended, within 5 s and 1.5 m), and the median difference gives the offset.
  On recorded rounds the middle half of the matches agree within 16 ms. A
  trace with no kills to match uses `started_at`.
- **Reading a trace:** a GET signed with SigV4 (`traces.go`, the uploader's
  signer), streamed through gzip and a JSON decoder that keeps only each
  sample's x and y. The largest trace so far (6.9 MB gzipped, a 28-minute
  round with 12 players) reads in 0.5 s and keeps 4.5 MB of positions.
- **Speed:** the slowest of 1x, 2x, 3x, 5x, 10x, ... 240x that fits the span
  into 90 s of video (a 20-minute round plays at 15x), or the model's choice
  up to 180 s of video.
- **Size and cost:** 15 fps at the heatmap's size. A 20-minute round takes
  about 2 s and comes out around 1 MB. A video over 9.5 MB is encoded again
  at lower quality, then refused (Discord's limit for bots on a server
  without boosts is 10 MB). One video is made at a time, with a 90 s limit,
  on 4 encoder threads. Encoding takes about 110 MB on top of the bot's
  usual memory, so the pod's memory limit has to allow for it.
- **Encoding:** FFmpeg 9.0 with libx264, through
  [go-astiav](https://github.com/asticode/go-astiav), built from source in
  the Dockerfile with only the x264 encoder, the MP4 muxer and swscale, and
  linked statically, so the image only adds glibc (`distroless/cc`). The MP4
  is written in memory and its index moved to the front (`faststart.go`), so
  Discord can show the seek bar before the whole file loads. The cgo code is
  behind the `astiav` build tag: a plain `go build` or `go test` needs no
  FFmpeg, and the bot built that way doesn't offer the tool.

Movement needs the trace bucket's settings:

| Variable | |
| --- | --- |
| `TRACE_S3_ENDPOINT` | The object gateway, `scheme://host[:port]`. Unset: no movement. |
| `TRACE_S3_BUCKET` | Default `tug2-traces`. |
| `TRACE_S3_REGION` | Default `us-east-1` (for the signature). |
| `AWS_ACCESS_KEY_ID`, `AWS_SECRET_ACCESS_KEY` | The bucket claim's credentials (its Secret, `tug2-traces`). |

`TestPlaybackLive` plays a recorded round end to end against a real stats
database and bucket (see the test for its variables); with `-tags astiav`, in
the test image, it encodes the video too.

## Deployment: run exactly one replica

Run **one** replica, and in Kubernetes use the `Recreate` strategy rather
than `RollingUpdate`, so an old and a new pod never run at the same time.

Every connection made with the bot's token receives every message. Two
running copies would both answer each mention. The second would fail to start
a thread, which the first already made, and post an error. Both would answer
every follow-up, and each keeps its own rate-limit counts, so limits would be
doubled. Discord's sharding only splits *servers* between connections, so it
doesn't help a bot that lives in one server.

One replica is enough: the bot spends nearly all its time waiting on the
model, and `MAX_CONCURRENT_QUESTIONS` controls how many questions it answers
at once. It keeps no state that a restart loses, apart from rate-limit counts,
any answer in progress and the data behind recent heatmaps' buttons, so a
crashed pod just needs restarting. Point the
liveness probe at `/livez` and readiness at `/readyz` on `HEALTH_ADDR`.

## Configuration

| Variable                        | Default            | Description                                                                                                         |
| ------------------------------- | ------------------ | ------------------------------------------------------------------------------------------------------------------- |
| `DISCORD_TOKEN`                 | _(required)_       | Bot token.                                                                                                          |
| `DISCORD_CHANNEL_ID`            | _(required)_       | The channel the bot answers mentions in, or several channel IDs separated by commas (`111,222`).                    |
| `LLM_PROVIDER`                  | _(auto)_           | `anthropic` or `gemini`. Auto-detected from `LLM_MODEL` (`gemini-*`) or configured credentials when unset.          |
| `GEMINI_API_KEY`                | _(one of)_         | Google AI Studio / Gemini Developer API key (or use `GOOGLE_API_KEY`). See [LLM API authentication](#llm-api-authentication). |
| `GEMINI_BASE_URL`               | _(empty)_          | Optional base URL override for the Gemini API (proxies/testing).                                                    |
| `ANTHROPIC_API_KEY`             | _(one of)_         | Claude API key. Alternatively use workload identity federation; see [LLM API authentication](#llm-api-authentication). |
| `ANTHROPIC_FEDERATION_RULE_ID`  | _(one of)_         | Workload identity federation: the federation rule's ID.                                                             |
| `ANTHROPIC_ORGANIZATION_ID`     | _(with WIF)_       | Workload identity federation: your Anthropic organization ID.                                                       |
| `ANTHROPIC_IDENTITY_TOKEN_FILE` | _(with WIF)_       | Workload identity federation: path to the workload's OIDC token, re-read on every exchange. Or pass the token itself in `ANTHROPIC_IDENTITY_TOKEN`. |
| `ANTHROPIC_SERVICE_ACCOUNT_ID`  | _(optional)_       | Workload identity federation: the service account to act as, if your rule needs it.                                 |
| `ANTHROPIC_WORKSPACE_ID`        | _(optional)_       | Workload identity federation: the workspace, if the rule spans several.                                             |
| `SERVERS`                       | _(required)_       | JSON array of servers; see below. The first is the default when a question doesn't name one.                        |
| `LLM_MODEL`                     | `claude-haiku-5-5` / `gemini-3.8-flash` | Model ID for the active provider (e.g. `claude-sonnet-5-5`, `gemini-3.8-flash`, `gemini-2.5-pro`). |
| `LLM_EFFORT`                    | `low`              | `low`, `medium`, `high`, `xhigh` or `max`. Higher thinks harder and costs more.                                     |
| `LLM_MAX_TOKENS`                | `8000`             | Output token cap per model call, thinking included.                                                                 |
| `LLM_MAX_CONTEXT_TOKENS`        | `80000`            | Input token cap for any single model call. See [Limits per question](#limits-per-question).                         |
| `LLM_MAX_TOOL_CALLS_PER_ROUND`  | `4`                | Tool calls run from one model response; extras are refused.                                                         |
| `LLM_MAX_TOOL_ROUNDS`           | `8`                | Maximum model↔tool round trips for one question.                                                                    |
| `LLM_TOKENS_PER_QUESTION`       | `150000`           | Total tokens one question may use across all its model calls; `0` for no cap. See [Limits per question](#limits-per-question). |
| `HISTORY_MESSAGES`              | `40`               | Thread messages sent as context (max 100).                                                                          |
| `THREAD_TITLES`                 | `true`             | Have the model title each thread the bot starts, with a separate small call.                                        |
| `THREAD_AUTO_ARCHIVE_MINUTES`   | `60`               | Inactivity before the bot's threads auto-archive: `60`, `1440`, `4320` or `10080` (Discord's only values).            |
| `GITHUB_REPO`                   | _(empty)_          | `owner/name`, e.g. `solidDoWant/tug2`.                                                                              |
| `GITHUB_APP_ID`                 | _(empty)_          | The GitHub App's ID.                                                                                                |
| `GITHUB_APP_PRIVATE_KEY_FILE`   | _(empty)_          | Path to the app's private key (`.pem`). Or pass the PEM itself in `GITHUB_APP_PRIVATE_KEY`.                         |
| `GITHUB_APP_INSTALLATION_ID`    | _(looked up)_      | Optional; skips the startup lookup of the app's installation on the repo.                                           |
| `GITHUB_ISSUE_LABELS`           | `from-discord`     | Comma-separated labels added to every filed issue.                                                                  |
| `GITHUB_BUG_LABEL`              | `bug`              | Extra label for bug reports (empty for none).                                                                       |
| `GITHUB_FEATURE_LABEL`          | `enhancement`      | Extra label for feature requests (empty for none).                                                                  |
| `RATE_LIMIT_QUESTIONS_PER_HOUR` | `20`               | Per user; `0` disables.                                                                                             |
| `RATE_LIMIT_ISSUES_PER_DAY`     | `5`                | Issues and comments each user can post per day, counted together; `0` disables.                                     |
| `MAX_CONCURRENT_QUESTIONS`      | `4`                | Questions answered at once across everyone; others wait. Each user also gets one question at a time.                |
| `USER_LIMITS` / `_FILE`         | _(empty)_          | Per-user overrides of the two limits above; see [Per-user limits](#per-user-limits).                                |
| `CHANNEL_DESCRIPTIONS` / `_FILE` | _(empty)_         | Optional descriptions of channels for the model; see [Reading other channels](#reading-other-channels).              |
| `STATS_DB_URL`                  | _(empty)_          | Read-only Postgres connection string for `query_stats`; see [SQL access](#sql-access). Empty disables the tool.     |
| `LOADOUT_DB_URL`                | _(empty)_          | Read-only Postgres connection string for the loadoutsaver database, for `get_saved_loadouts`; see [Saved loadouts](#saved-loadouts). Empty disables the tool. |
| `A2S_TIMEOUT_MS`                | `3000`             | Timeout for server queries.                                                                                         |
| `HEALTH_ADDR`                   | `:8080`            | Serves `/livez` (process up) and `/readyz` (connected to Discord).                                                  |
| `METRICS_ADDR`                  | `:9090`            | Serves Prometheus `/metrics`; see [Metrics and dashboard](#metrics-and-dashboard).                                  |
| `MODEL_PRICING_URL`             | `https://models.dev/api.json` | models.dev-compatible JSON pricing catalog used to derive `discordbot_model_cost_usd_total`. Set to `off` or `none` to disable. |
| `MODEL_PRICING_REFRESH`         | `24h`              | How often to refresh `MODEL_PRICING_URL` (minimum `5m`).                                                            |

`SERVERS` example, with a separate stats-api instance per server:

```json
[
  {
    "name": "main",
    "description": "the main public server",
    "stats_api_url": "http://stats-api-main.insurgency.svc",
    "public_stats_api_url": "https://stats.example.com",
    "query_address": "game.example.com:27000",
    "stats_db_schema": "public",
    "loadout_db_schema": "public"
  },
  {
    "name": "test",
    "description": "the test server, where changes are tried before main",
    "stats_api_url": "http://stats-api-test.insurgency.svc",
    "public_stats_api_url": "https://test-stats.example.com",
    "query_address": "game.example.com:27001",
    "stats_db_schema": "insurgency-test",
    "loadout_db_schema": "insurgency-test",
    "loadout_codes": true
  }
]
```

- `loadout_codes` adds a `!loadcode` code to each suggested loadout. Set it
  only once the server runs a LoadoutSaverSlots with `sm_loadcode`, or players
  get an unknown command.

- `stats_api_url` is the address the bot itself calls, typically in-cluster.
  It is never shown to users or to the model.
- `public_stats_api_url` is where users can reach the same instance. The bot
  shares it, plus its `/docs` page, when someone asks how to use the API.
  Leave it out to keep that server's API private; the bot will say so.
- Both URLs include any `BASE_PATH` that instance runs with.
- Leave `stats_api_url` or `query_address` empty to turn off stats or live
  status for a server. `query_address` is the game port: main is 27000 and
  test is 27001, not Source's default 27015.
- `stats_db_schema` is the server's schema in the `STATS_DB_URL` database, for
  `query_stats`. Leave it out to keep that server out of SQL access.
- `loadout_db_schema` is the server's schema in the `LOADOUT_DB_URL` database,
  for `get_saved_loadouts`. Leave it out to keep that server's saved loadouts
  private.

All configuration errors are reported together at startup.

## Limits per question

Every model call resends the whole conversation so far, including everything
the tools have returned. A question that reads a lot therefore costs more
with each step. These limits bound one question:

| Limit                               | Default | Setting                        |
| ----------------------------------- | ------- | ------------------------------ |
| Tokens across all its model calls, cache reads at a tenth | 150,000 | `LLM_TOKENS_PER_QUESTION` |
| Input tokens for any single call    | 80,000  | `LLM_MAX_CONTEXT_TOKENS`       |
| Output tokens per call (incl. thinking) | 8,000 | `LLM_MAX_TOKENS`             |
| Model↔tool rounds                   | 8       | `LLM_MAX_TOOL_ROUNDS`          |
| Tool calls run from one response    | 4       | `LLM_MAX_TOOL_CALLS_PER_ROUND` |
| Time                                | 3 min   | -                              |

Individual tools are bounded too: `read_channel` returns at most 50 messages
and `search_channels` 25, each at most about 40,000 characters, `read_issue`
returns about 28,000 characters at most (an 8,000-character body and 10
comments of up to 2,000), leaderboard pages are at most 25 rows, and any
stats response is cut at 64 KB.

The token budget counts cache reads at a tenth, their price. Every call
rereads the tools, system prompt and table descriptions (about 36,000 tokens)
from the cache, so counting them in full used up the budget after three or
four lookups however little each one returned.

After running a round's tools, the bot estimates the next call's size
(everything so far plus the new results). If that call would push the
question over its token budget or past the per-call cap, it doesn't happen.
The results are withheld and replaced with a note telling the model to answer
from what it already has and say what it couldn't check, which it does in
one final call. If it asks for more lookups anyway, the bot replies with
whatever text it has rather than looping. That final call
is never larger than the previous one plus its output. So "summarise the last
500 changelog posts" gets a partial answer covering the most recent ones,
not a silent cut-off or a runaway bill.

### Worst-case cost

With the defaults and no cache hits, one question processes at most about
254,000 tokens: the 150,000 budget, plus one call's output of overshoot, plus
the final call (at most 80,000 + 8,000 input and 8,000 output). Cache hits let
it process more, but each one costs a tenth, so the cost below is still the
ceiling. The 80,000 per-call cap keeps
every call under the 100,000-token prompt size above which Claude Haiku 5.5
charges five times as much. At Haiku 5.5's rates ($0.10 in /
$0.50 out per million tokens, and $0.125 for input written to the cache), the
most a single question can cost is about **6 cents**. That assumes the worst
case of no cache hits. A typical stats question is two calls of a few thousand tokens,
about a tenth of a cent. `LLM_EFFORT` changes how much the model thinks,
which mostly affects typical cost; the limits above set the ceiling.

These figures are for Haiku 5.5. With a bigger `LLM_MODEL`, multiply by its
price, and lower the limits to match.

### Prompt caching

Requests use prompt caching, so repeated context is billed at a tenth of the
input price instead of in full:

- **Tools and system prompt:** identical on every request, so after the first
  question every call reads them from the cache.
- **Within a question:** each tool round resends the conversation so far.
  Automatic caching puts a breakpoint at the end of every request, so each
  round reads everything before it from the cache and pays full price only for
  the new tool results.
- **Follow-ups in a thread:** the history is rebuilt from the thread on every
  message. Each user message carries its own posting time, so earlier messages
  render to the same bytes every time and the shared history is read from the
  cache. The previous question's tool calls aren't part of the rebuilt
  history, so the cache covers the history up to the bot's last reply.
- **Lifetime:** 5 minutes, refreshed on every read. A follow-up after a
  longer pause rebuilds the cache (a 1.25× write on the history). At Haiku
  prices that costs less than a 1-hour cache would.
- **Settings:** `tool_choice`, thinking and effort never change between
  requests, since changing any of them would invalidate the cached
  conversation.
- **Long threads:** once a thread has more than `HISTORY_MESSAGES` messages,
  the oldest drop off the front, so only the tools, system prompt and the
  thread's first message stay cached.

Each model call is logged with its token usage (`input_tokens`,
`cache_read_tokens`, `cache_write_tokens`, `output_tokens`) and the running
total for the question (`question_tokens`), so cache hit rates can be checked
from the logs. A question that hits a limit logs a warning saying which one.
The token limits count cached tokens too, so they bound size and cost
conservatively.

## Logs

Logs are JSON lines on stderr. Every line logged while answering a question
(`question`, `model response`, `tool call`, `query_stats`, `renamed thread`, `answered`, and any errors)
carries the same three fields, so one request's lines can be pulled out
together:

- `message`: the ID of the Discord message that asked. For an `/ask`
  question it is the bot's response message, which shows the question.
- `thread`: the thread the answer went to. Filter on it to see a whole
  conversation.
- `user`: the asker's Discord user ID.

`question` holds the asked message's text (`text`, cut at 2000 characters).
Each `query_stats` call also logs a `query_stats` line, the record tug2#86
reviews to choose the stats database's indexes: `server`, `outcome` (`ok`,
`timeout` for the 3 s statement timeout, `error`, or `rejected` when the SQL
was refused before reaching the database), `duration_ms`, `rows`, `truncated`,
`sql` and `error`. Postgres's own statistics (`pg_stat_statements`,
`auto_explain`) only count statements that finish, so the timeouts are only
here.

A message link is `https://discord.com/channels/<guild>/<thread>/<message>`
for a follow-up in a thread. For the question that started a thread, the
message lives in the parent channel and shares the thread's ID.

## Metrics and dashboard

Prometheus metrics are served on `METRICS_ADDR` (`:9090`), a separate port
from the probes. Labels never include user IDs, names, question text or
thread IDs, so series stay bounded and personal data stays out of Prometheus;
per-user detail is in the logs.

| Metric                                         | Type      | Labels             | Notes                                                                                                   |
| ---------------------------------------------- | --------- | ------------------ | ------------------------------------------------------------------------------------------------------- |
| `discordbot_questions_total`                   | counter   | `outcome`          | `answered`, `limited`, `refused`, `error`, `rate_limited` (user over limit), `busy` (one already running), `silent` (a thread message not meant for the bot). |
| `discordbot_question_limits_total`             | counter   | `limit`            | Which per-question limit was hit: `rounds`, `budget`, `context`, `output`.                              |
| `discordbot_question_duration_seconds`         | histogram |                    | Time to answer, for questions that reached the model.                                                   |
| `discordbot_question_tokens`                   | histogram |                    | Tokens processed per question, against `LLM_TOKENS_PER_QUESTION`.                                       |
| `discordbot_questions_in_progress`             | gauge     |                    |                                                                                                         |
| `discordbot_model_requests_total`              | counter   | `model`, `result`  | `ok`, `rate_limited` (429), `overloaded` (529), `server_error`, `client_error`, `network`.               |
| `discordbot_model_request_duration_seconds`    | histogram | `model`            |                                                                                                         |
| `discordbot_model_tokens_total`                | counter   | `model`, `type`    | Billed tokens: `input` (uncached), `cache_read`, `cache_write`, `output` (thinking included).            |
| `discordbot_tool_calls_total`                  | counter   | `tool`, `result`   | `ok`, `error`, `skipped` (not run because of a limit).                                                  |
| `discordbot_tool_call_duration_seconds`        | histogram | `tool`             |                                                                                                         |
| `discordbot_model_cost_usd_total`              | counter   | `model`, `type`    | Estimated LLM API spend in USD at list prices, derived from `MODEL_PRICING_URL`.                       |
| `discordbot_issues_total`                      | counter   | `kind`, `action`   | `kind` is `bug`, `feature` or `comment`; `action` is `drafted`, `filed` (posted, for comments), `cancelled`, `superseded`, `failed`, `rate_limited`. |
| `discordbot_discord_connected`                 | gauge     |                    | 1 while the gateway connection is up.                                                                   |
| `discordbot_discord_connection_events_total`   | counter   | `event`            | `connect`, `disconnect`, `resume`.                                                                      |
| `discordbot_info`                              | gauge     | `provider`, `model`, `effort`, `tokens_per_question`, `issues_enabled`, `auth` | Always 1; the running configuration. |
| `go_*` / `process_*`                           | various   |                    | Go runtime and process collectors.                                                                      |

[`grafana-dashboard.json`](grafana-dashboard.json) is a Grafana dashboard for
these: estimated spend, cost per question, cache hit rate, question outcomes
and limits, time to answer, LLM API results and latency, tool calls and errors,
issue filing, Discord connection, and runtime. Import it and pick the
Prometheus data source.

Spend is estimated directly by the bot (`discordbot_model_cost_usd_total`) from
API token counts and the pricing catalog configured in `MODEL_PRICING_URL`
(default `https://models.dev/api.json`, refreshed every `MODEL_PRICING_REFRESH`
using ETag caching), so switching models needs no manual price edits in
Grafana. Token counts come from the API's own usage figures, so the estimate
tracks list prices closely, though your provider's billing console remains the
source of truth.

Useful alert signals: `discordbot_discord_connected == 0` for a few minutes;
spend rate from `discordbot_model_tokens_total` above a threshold; a rising
share of `discordbot_model_requests_total{result!="ok"}`; and
`discordbot_tool_calls_total{result="error"}` by tool, which catches a stats
API, game server or channel the bot can't reach.

## Safety notes

- The model only has the tools above. Stats and server status are read-only,
  and issues need a human click.
- Player names from the server query, issue titles, bodies and comments, and
  stats are passed to the model as data; the system prompt tells it not to follow instructions in them.
  Even if it did, the worst case is a misleading answer or a draft the reporter
  has to confirm.
- GitHub access is a GitHub App limited to issues on one repository. Nothing
  is filed as a person. `read_issue` only reads that repository's issues
  (not pull requests, and not issues transferred elsewhere), and
  `draft_comment` only comments on issues the app filed itself.
- The model can only read channels where the bot has View Channel and Read
  Message History, so keep the bot out of private channels. Channel text is
  treated as data, like everything else the tools return.

## Development

```sh
make test        # unit tests
make test-video  # map_playback's tests with the real encoder, in Docker
make binary      # build for the local platform (without video)
make push VERSION=x.y.z CONTAINER_REGISTRY=<registry>/tug2
```

Integration tests run against real services when their variables are set:

```sh
# stats tools, against the stats-api dev stack (cd ../stats-api && docker compose up, then seed it)
STATS_API_URL=http://localhost:8080 go test -run TestToolsAgainstStatsAPI ./...

# live server query
A2S_ADDR=host:27000 go test -run TestQueryServerLive -v ./...
```
