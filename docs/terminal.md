# Dayhand in the terminal

`dayhand` is two things in one command: plain commands for people, scripts and agents
(`dayhand add`, `dayhand done 3`), and `dayhand ui`, the plan full screen in the terminal. Both use your
server's MCP tools with the key that `dayhand login` stored, so every change shows up in the apps at
once and is signed `cli` in the history. Installing it: [Install](install.md#command-line-dayhand).

## Everyday commands

| To | Run |
|---|---|
| See Today | `dayhand` (or `dayhand today`) |
| Add a task | `dayhand add Call the accountant --due "fri 2pm"` |
| See every open task | `dayhand list`, `dayhand list -p Work --due-before eow` |
| See the board | `dayhand board` |
| Finish a task | `dayhand done 3` (several at once: `dayhand done 3 4 now`) |
| Move it to another day | `dayhand move 3 "next mon 9am"` (`none` removes the day) |
| Work on it now, and note where you stopped | `dayhand now 3 --note "waiting for the bank"` |
| Read or change its note, checklist or fields | `dayhand note 3`, `dayhand checklist 3`, `dayhand edit 3` |
| See a task with who changed what | `dayhand show 3` |
| Delete and restore | `dayhand rm 3`, `dayhand trash`, `dayhand restore 3` |
| Check what a date phrase means | `dayhand when "in 3 days at 8:15"` |
| Try a change without saving it | add `--dry-run` to the command |

Tasks are referred to by number (`3` or `#3`), `now` for the now task, or their id. Dates are English
phrases in your time zone from the server settings ([dates](cli.md#topic-dates)). Bulk changes
[may ask for confirmation](cli.md#prompts) (or require `--yes` in a script). Every command and option:
[command reference](cli.md), also as `dayhand help <command>` and the manual page `man/dayhand.1`.

## dayhand ui

```sh
dayhand ui
```

It opens full screen with five views: **Today**, the **Board** (to do, in progress, done), the **Week** (today and the next six days as bars, the selected day
in full below) the **Trash** and **Agents**. `Enter` opens a task with its history, which names who made each change:
`app`, `cli` or `agent: <name>`, so an agent's edits stand out; details also show, when set, who claimed the work, the acceptance criteria, plan, proof and what it waits on or is blocked by.

The agenda on Today, **To plan**, the week that starts today, the keys `z` and `M` and the refresh rules
below (60 seconds by default, doubling up to 300, and when projects reload) are available in a later release
of the command line. 0.15.1, the version on npm and Homebrew, does not have them and refreshes every 12 seconds.

**Today** is an agenda, like Today in the Mac app:

- a strip of the next days (as many as fit, up to 14), today in reverse and a dot for each open task, up
  to three; a terminal shorter than 18 rows leaves it out;
- one sentence about the day: how many tasks are on today's plan, how many have a time, repeat or are
  overdue, then what plan health asks of you (approval requests, blocked tasks, agents paused…) in its colour;
- the now task with its resume note, today's tasks by time with the time on the left and a bar `▌` in the
  colour of the status (blue to do, yellow in progress, green done, red overdue), those without a time
  under **Any time**, and **Done today** folded: `z` unfolds and folds it;
- **To plan**: the overdue tasks, the open tasks without a day and those of the next three days. From
  120 columns it is a column beside Today, `l` and `h` jump between the two and `j` walks on into it.
  In a narrower terminal the overdue tasks lead Today and `l` shows To plan in its place (`h` or `Esc`
  goes back); the heading says how many tasks it holds.

Without colour (`NO_COLOR`, `--no-color`) the status marks `○ ◐ ✔`, the headings and the reversed date
still say what the colours do.

The keys most people need:

| Key | Does |
|---|---|
| `j` `k` (or the arrows) | Next and previous task |
| `h` `l` | Board column, week day; in Today, Today and To plan |
| `z` | In Today: show or hide the tasks done today |
| `Tab`, `1` `2` `3` `4` `5` | Next view; Today, Board, Week, Trash, Agents |
| `p`, `A`, `X` | In Agents: pause or resume changes; accept or reject a proposal (`Enter` opens a request, a digit picks an option, `Enter` confirms) |
| `a` | Add a task: `Pay rent +home fri 2pm` (title, then `+project`, the date last) |
| `Space` or `x` | Done or not done |
| `s` | Start (doing) or stop (to do) |
| `n`, `N` | Make it the now task with a resume note; clear the now task |
| `e`, `E` | Edit title, day and resume note; title and note in `$EDITOR` |
| `m` | Move: `tomorrow`, `fri 9am`, `none` |
| `d`, `u`, `r` | To the trash (asks first), undo, restore |
| `/` | Narrow the task list ([filter syntax](cli.md#topic-ui)) |
| `?`, `q` | Every key; quit |

The full list is `?` in the app, `dayhand help ui` and [the reference](cli.md#topic-ui). The layout and
keys follow vim and lazygit.

- **Quick add** (`a`) previews the line before `Enter` adds it. Date phrases and project tokens follow
  [the quick-add rules](cli.md#topic-ui).
- **The mouse** selects and scrolls. Mouse reporting stops the terminal's own text selection: hold
  `Shift` while dragging to select anyway, or start `dayhand ui --no-mouse`. `M` turns mouse
  reporting off so you can select and copy text with the mouse, and `M` again turns it back on.
- **Refresh**: what is on screen is read again every 60 seconds by default, doubling after three
  unchanged polls up to 300 seconds; any key or changed data restores the base interval
  (`--interval 10` to `300`). Reads stay within the key's limits of 120 reads and 60 changes a minute;
  `R` refreshes now. Without a connection it keeps the last data on screen, says so in red, and tries again.
  Ticks read only the current view (Today with plan health and To plan) and open task. Projects
  reload on entry, view changes, your changes and `R`; projects also reload when
  a task on screen names a project created elsewhere. A new project without tasks reaches quick-add
  and filters after `R` or a view change. Your changes still refresh immediately.
- **Colours** are the terminal's 16 ANSI colours, so your terminal theme applies.
- **Language**: the screens speak English, Polish, German, Spanish, French, Brazilian Portuguese,
  Japanese or Simplified Chinese, following `--lang`, then `DAYHAND_LANG`, then the locale (`LC_ALL`,
  `LC_MESSAGES`, `LANG`). Date phrases, the other commands, `--json` and error codes stay English.
- `--view week` opens another view first.

`dayhand ui` shows the plan while it is open; it has no reminders. For reminders on a computer, use the
[macOS](macos-app.md) or [Linux](linux.md) app. On Omarchy, a launcher entry and a key make it an app of
its own: [dayhand ui on Omarchy](omarchy.md).

## Several servers and profiles

`dayhand login --url <address>` stores a key per server address. `config.toml` can name profiles and
aliases:

```toml
default_profile = "personal"

[profiles.personal]
url = "https://<deployment>.convex.site"

[profiles.work]
url = "https://<other>.convex.site"

[aliases]
week = "list --due-before eow"
```

`dayhand --profile work`, or `DAYHAND_PROFILE=work`, picks one; `dayhand week` runs the alias.
`dayhand whoami` shows which server, profile, key source and file are in use. Where the file lives and
how the URL and key are chosen: [config](cli.md#topic-config). The key itself never goes into
`config.toml`: `dayhand login` keeps it in the system keychain (macOS Keychain, Windows Credential Manager,
the Secret Service on Linux) or, without one, in a file only you can read ([login](cli.md#topic-login)).

## For scripts

- `--json` prints exactly what the server's tool returns, in a shape described by the
  [schemas](schemas/); `--plain` prints tab-separated rows without headers.
- Errors with `--json` are one JSON line on stderr, and the exit code says what to do next: 2 a usage
  error, 3 no or a wrong key, 4 not found, 5 the server is unavailable or the key made too many calls,
  6 refused by the task's state, 7 refused by the owner ([exit codes](cli.md#exit-codes)).
- After exit 5, run the same command again with the `--client-id` the error names: a change is never
  applied twice ([retries](cli.md#retries)).
- `dayhand` never asks anything without a terminal (`--no-input` or `DAYHAND_NO_INPUT=1` make sure).
- `DAYHAND_URL` and `DAYHAND_API_KEY` win over the stored login, so a script or an agent can use its own
  key ([agents](agents.md)).
