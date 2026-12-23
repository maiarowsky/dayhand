# dayhand

`dayhand` is the Dayhand command line client. Every command is one or more calls of the MCP tools the
agent uses (`/mcp`), so the terminal, the app and an agent share one set of operations, and
`dayhand call <tool> '<json>'` reaches any tool directly. `dayhand key`, `dayhand webhook` and `dayhand import`
use the REST API instead (`/api/v1`, backend 0.8.0, [docs/api.md](../docs/api.md)): keys that
only read or write and expire, for other tools; signed webhooks; importing Dayhand JSON,
iCalendar or Todoist CSV.

`dh` is the same command with a shorter name. On Debian and Ubuntu, debhelper has a `dh` of its
own (`/usr/bin/dh`), so type `dayhand` there. `hlm`, the name before Dayhand, still runs until
1.0 and warns on every run; the `HLM_*` variables and the `hlm` config folder are read too
([Renamed from Helm](../docs/rename.md)).

Requires Node.js 22.12 or newer; runs on macOS, Linux and Windows.

```sh
npm i -g dayhand                    # or: brew install maiarowsky/tap/dayhand; without installing: npx dayhand
dayhand login --url https://<deployment>.convex.site    # locally: http://127.0.0.1:3211
dayhand                             # Today
dayhand add Call the accountant --due "fri 2pm"
dayhand list --due-before eow --search accountant
dayhand ui                          # full screen: Today, board, week, trash, agents (? lists the keys)
source <(dayhand completion bash)   # or zsh, fish, powershell: dayhand help completion
```

In a checkout, build and link it from this folder instead: `npm ci --ignore-scripts && npm run build && npm link`
([every way to install](../docs/install.md)).

The package includes the backend for `dayhand server start` and `dayhand server deploy`; no checkout
is needed. [Your own server](../docs/deploy.md#run-your-own-server-in-5-minutes) explains backend
selection and the writable per-version copy.

For key creation, automatic sign-in during server setup, and credential storage, see
[signing in](../docs/cli.md#topic-login). `config.toml` holds the URL, profiles, aliases and the color
default (`dayhand help config`); the key never goes into it.
Remote servers require HTTPS; plain HTTP is allowed only for `localhost`,
`127.0.0.1` and `[::1]`. On macOS/Linux, a credentials file and its directory must belong to
the current user and be private (modes 600 and 700); unsafe permissions cause a config error,
not a warning or a fallback to another store.
Dates are English phrases resolved in your time zone (`dayhand help dates`, `dayhand when "next mon"`).

`dayhand ui` is the same client full screen, written with [Ink](https://github.com/vadimdemedes/ink)
(React for the terminal; Ink and React load only for this command). It shows Today, the board,
the week, the trash and agent controls, polls what is on screen (`--interval`) within the key's
limits, keeps the last data with a red status line when the server cannot be reached, and
shows who made each change in a task's history. Keys follow vim and lazygit; `dayhand help ui`
lists them, and [docs/omarchy.md](../docs/omarchy.md) turns it into an Omarchy app. Its screens
come in English, Polish, German, Spanish, French, Brazilian Portuguese, Japanese and Simplified
Chinese: `--lang`, then `DAYHAND_LANG`, then the locale (`LC_ALL`, `LC_MESSAGES`, `LANG`). The rest
of the CLI, `--json`, error codes and the MCP tools stay English.

Polling starts at 60 s by default and doubles after three unchanged polls, up to
300 s. Any key or changed data restores the base interval. Ticks read only the current view
(Today with plan health and To plan) and an open task. Projects reload on entry,
view changes, your changes and manual refresh (`R`); projects also reload when a task on screen
names a project created elsewhere. A new project without tasks reaches quick-add and filters
after `R` or a view change. Your changes still refresh immediately.
The base interval remains configurable from 10 to 300 s.

`y` copies the selected task from Today, Board, Week, Trash, agent proposals or task
details as plain text for a chat: id, title, status, project, due date/time and notes when present.
It uses `pbcopy` on macOS, `wl-copy`, `xclip` or `xsel` on Linux, and `clip` on Windows, with
OSC 52 as a fallback (for example over SSH). The terminal must allow OSC 52 clipboard writes;
that fallback reports sending the text, since the terminal does not confirm copying it.

The mouse selects and scrolls, and `M` turns mouse reporting off so you can
select and copy text with the mouse in the terminal; `M` again turns it back on.

For agents and scripts: `DAYHAND_URL` and `DAYHAND_API_KEY` win over the file and the keychain,
`--json` prints exactly the tool's `structuredContent` (schemas in
[docs/schemas](../docs/schemas)), errors are one JSON line on stderr, exit codes are distinct
(2 usage, 3 key, 4 not found, 5 server unavailable or rate limited: retry with the same
`--client-id`), `--dry-run` shows a change checked by the backend without saving it, and `dayhand`
never prompts without a terminal.
Give each agent its own key of kind `agent`; history then shows its changes as `agent: <key name>`.
For session-start context, use [`dayhand prime`](../docs/cli.md#dayhand-prime).
[docs/skills/dayhand/SKILL.md](../docs/skills/dayhand/SKILL.md) provides the agent guidance as an Agent Skill.

The full reference is generated from the command registry: [docs/cli.md](../docs/cli.md),
the man page [man/dayhand.1](../man/dayhand.1) (in the package, so `man dayhand` works after a global
install) and the agent skill. Regenerating them and the published pages:
[CONTRIBUTING.md](../CONTRIBUTING.md#the-dayhand-cli). Releases: [docs/release.md](../docs/release.md).

## Layout

```
src/bin/dayhand.ts    entry point (dayhand, dh); src/bin/hlm.ts runs it with a warning about the old name
src/main.ts           commander program built from the registry; aliases; dayhand help
src/run.ts            runs one command: context, output format, exit codes, --dry-run
src/registry/         the commands (single source for help, completion, docs/cli.md and tests)
src/transport/        MCP JSON-RPC, /devices and /api/v1 over HTTP
src/config/           environment, folders per system, config.toml, profiles, aliases
src/credentials/      API key: environment, OS keychain (@napi-rs/keyring), 0600 file
src/when/             English date phrases and calendar arithmetic in a time zone
src/render/           human (tables, colors, relative days) and plain (TSV) output
src/ui/               dayhand ui: controller (polling, changes, mouse), key reducer, screens as rows, Ink app
src/i18n/             dayhand ui's languages: en.ts is the source, one catalog per language, t() and plurals
src/completion/       dayhand __complete and the bash, zsh, fish and PowerShell scripts
src/docs.ts, man.ts, skill.ts   docs/cli.md, man/dayhand.1 and the agent skill, rendered from the registry
src/registry/packaged-backend.ts   the backend the package carries (backend/) and its per-version copy in the data folder
scripts/              gen-docs (npm run docs), pack-files (prepack), check-release (publish workflow)
backend/              the server's backend (setup scripts, convex/), copied from ../backend by prepack; not committed
tests/                unit tests (*.unit.test.ts) and tests against a real local Convex backend
```

## Tests

```sh
(cd ../backend && npm ci --ignore-scripts)   # the tests start the backend with its scripts
npm test                                      # builds, then runs everything
npm run test:unit                             # pure tests only (dates, config, output, completion)
npm pack                                      # create the release tarball locally (nothing is published)
```

The tests never touch the real keychain or config folder: every run gets its own
`DAYHAND_CONFIG_DIR` and keys go to a file. `tests/tty.test.ts` drives prompts and `$EDITOR` on a
real pseudo-terminal with node-pty, which ships prebuilt binaries for macOS and Windows only;
on Linux without a build toolchain those tests are skipped. `tests/terminal.ts` answers yes/no questions
without one, everywhere. `tests/ui.test.ts` drives `dayhand ui` on the pseudo-terminal and reads the
screen through a headless xterm (`tests/screen.ts`);
`DAYHAND_UI_SCREENS=<dir>` saves the screens it checks as text. `tests/shells.test.ts` runs the
completion scripts in whichever of bash, zsh, PowerShell and fish are installed.
