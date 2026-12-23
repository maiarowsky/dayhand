# Architecture

## One operations layer, thin identity layers

```
apps (Android, macOS, Linux) ──(JWT)──> convex/app.ts ┐
                                                      ├─> domain operations (convex/lib/*.ts)
AI agent ──(MCP, API key)──> /mcp (convex/mcp.ts) ───┤      registered as internal functions
Claude app ──(MCP, OAuth access token)──> /mcp ──────┤      in convex/ops.ts
dayhand CLI ──(MCP tools/call, API key)──────────────┤
integration ──(REST /api/v1, API key)──> convex/rest.ts ┘   (same tools, lib/restRoutes.ts)

apps ──(device token)──> /auth/token ─┐
     ──(pairing code)──> /auth/pair  ─┼─> convex/pairing.ts ──> convex/devices.ts
dayhand CLI ──(API key)──> /devices/* ┘

Claude app ──> /.well-known/*, /oauth/* (convex/oauthHttp.ts) ──> convex/oauth.ts
Android app ──(JWT)──> app.lookup/decideConnectionRequest ─┐
dayhand CLI ──(API key)──> /connections* ──────────────────┴──> convex/oauthOwner.ts

calendar app ──(secret address)──> GET /cal/<token>.ics ─┐
Android app ──(JWT)──> app.*CalendarFeed ────────────────┼─> convex/calendarFeeds.ts ──> lib/ical.ts
dayhand CLI ─(API key)─> /calendar/feed* (calendar.ts) ──┘
```

- Domain operations take the acting identity explicitly: `userId` and `actor` (`app`, `cli` or
  `agent`), plus `keyId` and `actorName` for changes made with an API key. They are exposed as
  Convex **internal** functions (`convex/ops.ts`), so no client can call them directly.
- `convex/app.ts` takes `userId` from the signed-in user (`ctx.auth`) and sets `actor: "app"`.
- `convex/mcp.ts` takes `userId` from the personal API key and sets `actor` to the key's kind
  (`cli` or `agent`), `actorName` to its name and `keyId` to its id; for an OAuth access token
  it sets `actor: "agent"`, `actorName` to the client's name and `connectionId` to the
  connection, and allows only the tools of the token's scopes ([oauth.md](oauth.md)). Arguments that try to set
  any of these are rejected. The `/devices/*` endpoints do the same. Around it:
  `lib/mcpTools.ts` (tool catalog, input schemas from the validators, output schemas from
  `docs/schemas` via the generated `lib/outputSchemas.ts`, behaviour hints),
  `lib/mcpContent.ts` (resources and prompts, read through the same internal queries) and
  `lib/mcpProtocol.ts` (the 2025 and 2026-07-28 protocol eras on one endpoint).
- `dryRun` exists only on the MCP layer: the internal mutation runs the operation, every check
  included, then throws its result, so Convex rolls the transaction back (`convex/ops.ts`).
- The CLI is an MCP client too, so app, agent and CLI run exactly the same code.
- `convex/rest.ts` is the REST API ([api.md](api.md)): each route of `lib/restRoutes.ts` names
  the MCP tool it runs, so it calls the same internal function with the same arguments. It adds
  only HTTP: problem details (`lib/problem.ts`), `Idempotency-Key` as `clientId`, `ETag` and
  `If-Match` (checked inside the mutation, `ops.ts`), `X-RateLimit-*` from the same per-key
  counters as `/mcp`. `lib/openapi.ts` builds the OpenAPI 3.1 document from the same table,
  validators and `docs/schemas`; `lib/toolResults.ts` holds the result and error shapes both
  surfaces share.
- Webhooks: `recordEvent` (`lib/core.ts`), which every change of a task goes through, also
  queues a message for each live webhook of the user that wants its type
  (`lib/webhookEvents.ts`), in the same transaction, so a rolled-back change (a dry run, an
  error) sends nothing. `convex/webhooks.ts` delivers it from the scheduler, signed per Standard
  Webhooks (`lib/webhookSign.ts`), to an address checked against SSRF (`lib/webhookTarget.ts`),
  and retries it with the same `webhook-id`.

## Data model (`convex/schema.ts`)

| Table | Purpose |
|---|---|
| `tasks` | `ref` (the user's task number), `title`, `note`, `dueDate` (YYYY-MM-DD), optional `dueTime` (HH:MM), `status` (`todo`/`doing`/`done`), `isNow`, `resumeNote`, `repeat`, optional `projectId` ([projects](#projects), since 0.13.0), `links`, `checklist` (items `id`, `title`, `done`), `reminders` (own reminders; absent = the defaults), agent work since 0.10.0 ([agent-work.md](agent-work.md)): `acceptance` (criteria `id`, `text`, `met`), `plan`, `proof`, `dependsOn`, `blockedReason`, `claimedBy`, `claimExpiresAt`; proposals since 0.11.0: `proposedAt` (waiting in the inbox), `source` (`kind`, `ref`, `url`), `requestedBy`, `returnTo` (webhook ids), `mergedInto`; `completedAt`, `archivedAt`, `deletedAt`, `createdAt`, `updatedAt`, `clientId` |
| `projects` | Since 0.13.0: the user's ordered project catalog; fields in [`convex/schema.ts`](../backend/convex/schema.ts), operations [below](#projects) |
| `taskEvents` | History: `actor`, `keyId` or `connectionId` and `actorName` (the API key or agent connection behind a `cli` or `agent` change), `action`, changed fields `before` and `after`, `at`, `clientId`, and for task changes `seq`, the position in the activity log (`list_events`) |
| `eventCounters` | Last activity log position given per user (`lastSeq`); every task change reads and writes it, so positions follow the commit order |
| `taskCounters` | Last task number given per user (`lastRef`) |
| `taskSources` | Since 0.11.0: which task each outside source (`kind`, `ref`) made, so one source makes one task; re-pointed when a proposal is merged, removed when the task is purged |
| `approvals` | Since 0.11.0: approval requests: `taskId`, `title` (what the agent wants to do), `detail`, `options` (`id`, `label`, `consequence`), `reversible`, `expiresAt`, `requestedBy`, `source` (`agent` or `policy`; a policy request also has `tool`, `argsHash`, `arguments`, `usedAt`), the decision (`decidedAt`, `optionId`, `note`, `decidedBy`), `clientId` |
| `agentControls` | Since 0.11.0: the owner's switch, one row per user: `pausedAt`, `pausedBy`, `reason` |
| `toolPolicies` | Since 0.11.0: one agent key's rule for one write tool or `*`: `keyId`, `tool`, `rule` (`allow`, `ask`, `deny`) |
| `apiKeys` | `name`, `kind` (`cli` or `agent`), `scope` (`read`, `write` or `full`; absent = `full`), `expiresAt`, `parentKeyId` (the key that created it through `/api/v1/keys`), SHA-256 `hash` of the key, `createdAt`, `revokedAt` |
| `pairingCodes` | One-time pairing codes: public `selector`, SHA-256 `secretHash` of the secret part, `createdBy`, `expiresAt` (10 minutes), `usedAt`, `failedAttempts` |
| `devices` | Paired phones: `name`, token `selector`, SHA-256 `secretHash`, `pairedBy`, `createdAt`, `lastUsedAt`, `revokedAt` |
| `authLimits` | Fixed-window counters, one row per bucket: failed `POST /auth/pair` attempts, and the OAuth limits (`oauth:*`: requests per client, registrations, wrong codes typed on the phone) |
| `callLimits` | MCP calls per API key or agent connection in the current one-minute window: `keyId` or `connectionId`, `kind` (`read` or `write`), `windowStart`, `calls` |
| `oauthClients` | Clients from Dynamic Client Registration: `clientId` (`helmc_…`), `name`, `redirectUris`, `createdAt`, `lastUsedAt` (clients with a metadata document URL are not stored) |
| `oauthRequests` | Authorization requests waiting for the phone: browser handle `selector` + `secretHash`, SHA-256 of the code shown (`userCodeHash`), client, `redirectUri`, `state`, PKCE `codeChallenge`, `scopes`, `resource`, then the decision (`userId`, `grantedScopes`, `approvedAt`/`deniedAt`) and the single-use authorization code (`codeHash`, `codeExpiresAt`, `codeUsedAt`) |
| `oauthGrants` | Agent connections: `userId`, client (`clientId`, `clientType`, `clientName`), `redirectUri`, `scopes`, `resource`, `createdAt`, `lastUsedAt`, `refreshExpiresAt`, `revokedAt` |
| `oauthTokens` | Access and refresh tokens of a connection: `kind`, `selector`, SHA-256 `secretHash`, `expiresAt`, `rotatedAt` (refresh), `scopes` (after a narrowing refresh) |
| `calendarFeeds` | The read-only calendar feed, at most one per user: `selector` and `secret` of the address `/cal/<selector><secret>.ics` (the secret is kept so the address can be shown again, [calendar.md](calendar.md#threat-model)), `createdAt` |
| `webhooks` | HTTPS endpoints for task events ([webhooks.md](webhooks.md)): `url`, `events`, `description`, signing `secret` (`whsec_…`, kept to sign), optional `keyId` (the API key that added it, since 0.15.0; revoking that key turns the webhook off), `failureStreak`, `lastSuccessAt`, `lastFailureAt`, `disabledAt`, `disabledReason` |
| `webhookDeliveries` | The delivery log: one message to one webhook, `eventId` (the `webhook-id`, the same on every retry), `type`, the exact `payload`, `status` (`pending`, `succeeded`, `failed`), `attempts` (time, duration, HTTP status or error), `nextAttemptAt`, `finishedAt`; 30 days |
| `settings` | `timezone` (default `Europe/London`), `summaryTime` (default `05:00`), `defaultReminderMinutes` (default `[0]`) |

## Rules

- **Today and overdue.** "Today" is the calendar date in the user's time zone. A task is
  overdue when it is not done, not archived, not in the trash and its `dueDate` is before
  today. This is decided in one place, `convex/lib/dates.ts` (`localDate`, `isOverdue`).
  Views accept an optional `at` (Unix ms) so clients can re-evaluate after midnight;
  Convex caches queries, so a subscribed client should pass the current time.
- **One now task.** `setNow` clears `isNow` on every other task of the user and moves the
  chosen task to `doing`. Leaving `doing`, completing, archiving or deleting clears it.
- **Repeat.** Completing a repeating task creates the next occurrence: the first date of the
  series after the due date that is also after today, or, for a rule counted from completion, the
  first date after today. For the app, "today" in both rules is the day it sent as `completedOn`
  for an offline completion, never later; otherwise a late completion does not create an overdue
  task. A series ends with `until` or `count`. The logic is one pure module, `convex/lib/repeat.ts`:
  `advance` for completing and `occurrences` for listing a series ahead; `convex/lib/rrule.ts` maps
  rules to and from RFC 5545 RRULE ([mcp.md](mcp.md#repeat-rules)). The Android app has the same
  logic in `domain/Recurrence.kt`.
- **The owner's controls.** Every change an agent makes (an `agent` key or an agent connection)
  first passes `gateAgentWrite` (`convex/lib/agentControls.ts`) inside the same mutation:
  paused agents are refused, a key's tool policy `deny` is refused, and `ask` needs an approval
  request decided "allow", used up by that change before it expires. The app and `cli` keys are
  never refused.
  Proposals (`proposedAt`) are left out of Today, the board, `list_all`, `ready` and the
  calendar until accepted ([agent-work.md](agent-work.md)).
- **Trash.** `softDelete` sets `deletedAt`; `restore` clears it. A daily cron
  (`convex/crons.ts`, 03:30 UTC) permanently removes tasks deleted more than 30 days ago,
  with their history.
- **Task numbers.** Adding a task (and a repeat's next occurrence) takes the next number from
  the user's `taskCounters` row. Numbers only grow, so a purged task's number is never given
  again. Every operation that takes a `taskId` also accepts `"#<number>"`.
- **History.** Every change writes a `taskEvents` row with the actor and only the changed
  fields. History is shown as `app`, `cli` or `agent: <key or client name>`. Settings, API key and device changes are recorded without a task id.
- **Idempotency.** Every mutation accepts an optional `clientId`. Adding a task with a
  `clientId` that already exists returns the existing task; any other operation whose
  `clientId` is already in the history is not applied again. A task change that changed nothing,
  or a completion of a task already done, still records its `clientId`, without a task id so it
  stays out of the task's history, so its retry cannot undo a change made since; it answers with
  the task as it is now. The Android outbox relies on this.

## Projects

Backend 0.13.0 adds projects in `convex/lib/projectOps.ts` and `convex/app.ts`; 0.13.1 exposes
[project tools over MCP](mcp.md#projects) and [REST routes](api.md#projects). CLI 0.15.0 adds
[project commands](cli.md#dayhand-project); Android 0.12.0 adds a
[Projects tab](../android/README.md#screens) with online-only project management, and the
unreleased macOS 0.4.0 a [project sidebar](../macos/README.md#projects); the Linux app does not read
projects yet.
Task tools accept project selectors; [JSON import](api.md#import) and
[Backlog.md transfer](backlog-md.md#using-it) can carry projects.

A task has at most one project; an absent `tasks.projectId` means no project. Tasks have no labels
(removed in 0.14.0, [Upgrading to 0.14.0](deploy.md#upgrading-to-0140)). The catalog is flat, ordered by `position`, with archived entries retained.
Names are unique per user after trimming, NFC normalization and lowercasing, including archived
projects; `"none"` is reserved for unassigned tasks. Field limits and allowed color tokens are
owned by [`PROJECT_LIMITS`](../backend/convex/lib/projectOps.ts) and
[`PROJECT_COLORS`](../backend/convex/lib/validators.ts), not client palettes.

- `app:listProjects` takes no arguments and returns every project, archived ones included, without
  counts. `app:listAll` remains the full task sync snapshot, with no project selector: apps filter
  and count their local tasks. Internal `ops:listProjects` instead takes `includeArchived` and `at`
  and returns `result` with per-project open, overdue, due-today and done counts, plus `noProject`
  open and overdue counts. Archived tasks, trash and proposals do not count.
- `app:addProject` returns `{ project }`. `fromLabel` and `removeLabel` from apps older than 0.14.0
  are accepted and ignored.
- `app:updateProject` returns the project; optional fields left out are unchanged, and `null`
  clears color, icon or note. `position` controls ordering; a new project defaults to the end,
  after the highest position including archived projects. `archived: true` excludes the project
  from the default `ops:listProjects` result, but leaves its tasks in place and visible in task
  views. A repeating task's next occurrence keeps its project, even after the project is archived.
- `app:deleteProject` is owner-only and returns `{ project, moved }`. If any task references it
  (including done, archived, trashed tasks and proposals), `moveTasksTo` is required: another
  non-archived project or `"none"`. No tasks are deleted. Bulk moves are bounded by
  `PROJECT_LIMITS.move`; move tasks individually first if deletion would exceed it.

The app mutations share the validators in [`args.ts`](../backend/convex/lib/args.ts) and the
internal operations in `ops.ts`. Changes are idempotent by `clientId`. Project changes record
`projectAdd`, `projectUpdate` or `projectDelete` history without a task id, so they are absent
from `list_events` and emit no task webhook. Each moved task instead gets its ordinary `update`
history entry and `task.updated` webhook. Upgrade and rollback requirements are in
[deploy.md](deploy.md#upgrading-to-0130).

## macOS snapshot cadence (coming soon)

The macOS `SyncEngine` sends its offline outbox in order before reading `app:listAll`, `app:listTrash`,
`app:getSettings` and `app:listProjects`. It starts at 60 seconds while active with a visible window, doubles
at every three unchanged merges to a 300-second cap, and uses at least 300 seconds in the background.
Local edits bypass the wait; user interaction, a changed merge, system wake and foreground return reset the active cadence
to 60 seconds without forcing a read, so returning or clicking often still reads at most once a minute. Project
calls take turns with snapshot rounds and write the server's answer locally without requesting a read. A round
that failed only because the Mac had no network is retried after 5 seconds, at most three times in a row.

Both task-list queries read **all** of the user's task documents before filtering. `app:listProjects` only reads
the project catalog, unlike `ops:listProjects`, which also scans tasks for counts. The complete trash, project
mapping and current settings remain necessary for the existing merger and reminders; none is omitted based on
which screen is visible. Plan health is separate: its age is checked after successful rounds, with additional
reads on task changes and explicit UI actions. A smaller server revision query could avoid unchanged full reads
later, but requires backend work. Details and virtual-clock query counts: [macOS sync](../macos/README.md#how-it-works).

## Authentication

- **Agent and CLI:** personal API keys (`dayhand_` + 32 random bytes, base64url), each with a
  name and a kind (`cli` or `agent`, default `agent`) that becomes the actor of its changes. Keys are generated in an
  action (mutations have a deterministic random source), shown once, and stored as SHA-256 only.
  A missing, wrong or revoked key gets HTTP 401. Each key may make 120 reads and 60 changes a
  minute over MCP (`convex/callLimits.ts`); a call over the limit is refused before it runs.
- **Agent connections (OAuth 2.1):** the Claude apps and other MCP clients get an access token
  (`helmat_…`, one hour) and a rotating refresh token (`helmrt_…`, 60 days) through an
  authorization code with PKCE, after the owner approves the request on the paired phone by the
  code its sign-in page shows. Tokens are selector + secret, stored as SHA-256, bound to
  `<issuer>/mcp`, and stop at once when the connection is revoked. Protocol and limits:
  [oauth.md](oauth.md); threats: [oauth-threat-model.md](oauth-threat-model.md).
- **App:** a custom ES256 JWT. The deployment trusts the public key given in `DAYHAND_JWKS`
  (a JWKS `data:` URI) for issuer `DAYHAND_JWT_ISSUER`, audience `helm`; `userId` is the token
  identifier `<issuer>|<subject>`. The deployment itself signs these tokens with
  `DAYHAND_JWT_PRIVATE_JWK`, an environment variable read only by `POST /auth/token`
  (`convex/lib/appToken.ts`); it checks that the key matches `DAYHAND_JWKS` and answers `503`
  when it does not.
- **Pairing:** `dayhand pair` (or the admin) creates a one-time code, valid 10 minutes. The phone
  exchanges it at `POST /auth/pair` for a long-lived, revocable device token, and the device
  token at `POST /auth/token` for an app JWT valid one hour. Codes and device tokens are
  selector + secret; only SHA-256 of the secret is stored and compared in constant time.
  Pairing failures are limited per deployment. `dayhand devices` and `dayhand revoke` manage
  devices; a revoked device gets no new JWTs. Protocol: [pairing.md](pairing.md); deployment
  and key migration: [deploy.md](deploy.md).
- **Tokens by hand:** `scripts/jwt.mjs` creates a key pair and tokens for tests;
  `scripts/app-token.mjs` (`npm run app-token`) signs a long-lived token from a key file for
  scripts and local development. The Android app pairs instead (version 0.2 took such a
  token pasted, and keeps one stored until the phone is paired).

## Reminders

Reminders and the morning summary are computed on the devices, not on the server: the server
stores only the settings (`summaryTime`, `defaultReminderMinutes`) and each task's own
`reminders` (which replace the defaults for that task). Each app plans them from its local copy
of the tasks, in the time zone from these settings, with the same rules: the Android app arms
AlarmManager ([android/README.md](../android/README.md#reminders-and-the-morning-summary)), the
macOS app leaves notifications with the system ([macos/README.md](../macos/README.md#how-it-works))
and the Linux app rings them while it runs ([linux.md](linux.md#notifications)).
