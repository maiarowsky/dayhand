# Changelog: Dayhand for macOS

Versions before 0.2.0 are described in the commit history (`git log -- macos`). The app has no
signed release yet; `scripts/build-app.sh` writes the version (`DAYHAND_VERSION`, by default the
latest one below).

## 0.4.0 (unreleased)

### Added

- **Projects** in the local database and sync, the groundwork for the project list in the sidebar: each task
  belongs to at most one project. Managing projects (name, colour, emoji icon, note, order, archive, and deletion
  with the tasks moved to another project or out of any) is online only: each change is made on the server at once
  (`app:addProject`, `app:updateProject`, `app:deleteProject`) and its answer written on the Mac. Without a server or
  a connection it says "Requires a connection to the server." and nothing is queued. Putting a task into a project
  the server has (`projectId` in `app:add` and `app:update`) works offline through the outbox, and quick add reads
  `+project` (`+strona-piekarni`). Behaviour, limits and the shared cases: [README.md](README.md#projects).
- **Sidebar** in the main window: Inbox, Today, All Tasks, No Project, the projects (colour or emoji, open count,
  reorder by dragging, new, edit, archive and delete), Done and Archived, and Trash, with ⌘1 to ⌘9 in the
  Go menu (Today, All Tasks, No Project and the first six projects). A task dragged onto a project, No Project or
  Today goes there; Task → Move to Project… (⇧⌘M) picks one. Without a connection, project changes say "Requires a
  connection to the server." and nothing is queued.
- **Lists** of every task, those without a project and a project's, in sections, with search in the
  toolbar and quick add into the list's project.
- **Board**: Today and every list as three status columns (To do, In progress, Done) with line icons and counts,
  cards with the project and chips for the day and the checklist, a card menu, drag between columns to
  change the status, and the task panel along the bottom.
- **Repeating tasks on a paired Mac without network**: completing one shows its next occurrence at once instead of
  after sync. The server still creates it, from the day the task was done on the Mac (`completedOn`, backend
  0.14.1), and the next snapshot fills in its criteria and plan; when another device completed the same occurrence
  first, only the server's next occurrence stays. Behaviour: [docs/macos.md](../docs/macos.md#offline-repeating).
- **Plan**: the week of Today or of a list as a grid of days and hours, task blocks with a bar of the project's
  colour, a block's popover with Open Task, and a folding Tasks drawer of status columns along the bottom:
  dragging a task onto an hour sets its day and time (by the half hour), onto a day's top only its day, onto a
  project in the sidebar its project. The toolbar's Board | Plan | List switcher (⌃⌘1, ⌃⌘2, ⌃⌘3) is kept between launches.

### Changed

- Calendar-led appearance: the plan shows a week or one day with pinned date headings, **Today**, ‹ › and a
  **Week**/**Day** control; blocks are lime (To do), olive (In progress) or graphite (Done) with a thin bar of the
  project's colour. Today, lists, the board and settings share its neutral surfaces and blue controls.
  Measurements: [docs/design.md](../docs/design.md#calendar-led-appearance).
- The main window: the sidebar of places replaces the Today/Trash chooser, and the selected task opens in a panel
  along the bottom instead of a details column. The window is at least 820 × 500 points.
- Today is an agenda: the title with the date, a strip of the next days (a dot per open task; a day clicked takes
  today's place until **Back to Today** or Escape), one sentence about the day ("Good morning. 6 on today's plan." with the tasks at a set
  time, the repeating ones, the overdue ones and what the plan health asks for), quick add, then the tasks by time
  with a bar in their status's colour, those without a time under **Any time**. **To plan** beside it lists the
  overdue tasks, those without a day and the next three days', with no button on the rows: the selected task gets a
  round button that moves it to today, tomorrow or another day, or archives it (also ⌘T, ⇧⌘T and ⌥⌘T, and
  **Another Day…** in the context menu); in a narrow window the overdue ones come back to the top of Today. The plan health card became the last part of the sentence, which opens the whole
  report and **Review**.
- The toolbar's field **Search, or add a task** (⌘K) searches as before, and Return adds what is typed as a task,
  with quick add's date phrases. The Board, Plan and List switch moved next to **+ Task**.
- The local database keeps projects and each task's project (migration v4); the next snapshot fills them in.
  Migrations v5 to v7 only clean up after development builds of 0.4.0, which queued project changes: v7 drops them
  from the outbox together with the projects the server never confirmed (their tasks stay, without a project).
- The offline queue holds task changes (and the settings) only, appended at the end and sent oldest first. A task
  goes only into a project the server has confirmed. When the server refuses an assignment because the project was
  archived or deleted on another device, the task stays, the assignment is taken off and the refusal shows as other
  refusals do. Projects match only by server id or `clientId`, never by name.
- With a server older than 0.13.0 (no projects) nothing on the Mac is lost: tasks keep syncing, sent without
  `projectId`, with no retry loop. Project changes and new assignments say "Needs backend 0.13.0 or later",
  localized, as does the status line.

### Fixed

- A task or change made while the server was paused, or when it ran out of time, could disappear from the Mac without
  reaching the server: an error of the server counted as a refusal. Now only a refusal with one of the backend's codes
  drops a change, and any other error keeps it until the server answers. A change that fails every time no longer
  holds up the rest: after three failures only the changes that build on it wait.
- Connecting to another server sent it the changes still waiting for the first one. Dayhand now asks **Replace the
  plan on this Mac?** first, as on the phone, with how many tasks, projects and waiting changes would go. After a yes
  the plan and those changes are erased before the new server's plan comes down. **Cancel** changes nothing.
- A task restored from the trash on another device during a poll could leave the Mac until the next poll, with its
  cached history and project: `app:listAll` and `app:listTrash` are separate queries, and a task that moved between
  them was in neither. A known task both lists miss is now read once more (`app:getTask`) before it may go.
- When the server was put back to an older copy, the newer tasks left the Mac. They now stay and are sent to the server
  again, and nothing is removed or sent when the server has none of the Mac's tasks. Details:
  [docs/macos.md](../docs/macos.md#agent-work-and-settings-on-the-mac).

### Removed

- **Labels** (the free tags on a task): Dayhand keeps only projects. The Labels section of the sidebar, the label
  lists, the label chips on rows and cards, the labels row of the task panel and label search are gone, and the app no
  longer sends `labels` (a change already queued with them is harmless; the server ignores them). Migration v8 drops
  the labels this Mac kept with their column; labels a server still sends are ignored.

### Known limitations

- A repeating task can lose its project when the project is archived on another device or the server is older
  (0.12.x): its next occurrence comes without a project. The task itself is never lost.
- A task put into a project offline can also end without a project when this Mac archives or deletes that project
  before the queue has been sent. The task itself is never lost.

## 0.3.0 (unreleased)

### Added

- **Repeat** and **Reminders** in the task details are now editors, with drafts validated before saving.
  Choices and usage: [README.md](README.md).

- **Trash** with **Restore** in the task sidebar, and per-task **History** in the details.
  Usage and offline behavior: [README.md](README.md).

- A **plan health card** above Today, with **Review** listing the waiting approval requests and proposals read-only.
- An **Agent** section in the task details, read-only: the claim and until when, acceptance criteria with ticks,
  the plan, the proof of completion, the tasks it waits for and why it is blocked.
- Settings → General → **Notifications** edits the morning summary time and the default reminders; the change goes
  through the outbox (`app:updateSettings`) and a snapshot taken while it waits does not undo it.
  Usage and limitations: [README.md](README.md), [docs/macos.md](../docs/macos.md#agent-work-and-settings-on-the-mac).

### Changed

- Repeating tasks completed without a server now create their next occurrence locally.
  Sync behavior and limitations: [docs/macos.md](../docs/macos.md#offline-repeating).
- The existing sidebar now switches between Today and Trash; the window keeps its two-column layout.
- The local database now caches server history; the cache leaves the Mac with a purged task.
  Migration details: [`AppDatabase.swift`](Sources/DayhandCore/Store/AppDatabase.swift).
- The local database also keeps each task's number and agent fields from the snapshot (migration v3) and the last
  plan health report.

## 0.2.2 (2026-10-24)

### Fixed

- A release build connected to a server no longer quits about 15 seconds after it starts. When the sync loop's
  wait between two polls ended, the app aborted (`swift_task_dealloc`: "freed pointer was not the last
  allocation"), so it closed again shortly after every start. The wait and the snapshot tool's pauses now sleep
  with `Task.sleep(nanoseconds:)`, as planning the notifications already does.

### Added

- `scripts/check-sync-loop.sh` runs the release app against a server that never answers and fails when the app
  ends before the time is up or the sync loop did not turn. `SignalTests` runs the wait many times.

## 0.2.1 (2026-10-24)

### Fixed

- The main window's content starts below the title bar again. Once Today held tasks while the status line
  ("Not connected to a server; tasks stay on this Mac.") was shown, the window's content grew taller than the
  window and slid up under it: the status line and its **Connect…** button were cut off at the top and quick add sat
  among the window buttons, next to the sidebar button and the title. The update button at the bottom of the
  sidebar was cut off the same way.

### Changed

- `DayhandSnapshots` also lays out the main window in a real window with its title bar and fails when the content
  does not fit it or quick add sits under the title bar.

## 0.2.0 (2026-10-24)

### Added

- **Eight languages**: English (the source), Polish, German, Spanish, French, Brazilian Portuguese,
  Japanese and Simplified Chinese, with each language's plural forms, in every window, the menu bar,
  the reminders and morning summary, the update window and Settings → Updates.
- Settings → General → **Language**: the Mac's languages (the default) or one of the eight. Dayhand's
  windows change at once and the planned notifications are made again in the new language; the menus
  that come with macOS follow after **Restart Dayhand**. `DAYHAND_LANG=<code>` starts the app in a
  language without changing Settings.
- Days and times follow the Mac's region (14:00 or 2:00 PM, "Fri 23 Oct" or "Fri, Oct 23").

### Changed

- The texts live in the string catalog `Localizable.xcstrings`; `scripts/compile-strings.sh` compiles
  it into the `.lproj` folders the package ships (SwiftPM does not compile string catalogs), and
  `Info.plist` lists the eight languages (`CFBundleLocalizations`).
- Date phrases in quick add and the date field stay English in every language ("fri 2pm").
