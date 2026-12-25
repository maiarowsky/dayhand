# Dayhand for macOS

Dayhand for macOS has Today, projects and task lists in a sidebar, each as a list, a board or a week
plan, quick add from the menu bar or a global shortcut, a task panel with the change history, the trash, reminders and the morning summary
as notifications, and works offline like the phone. It runs on macOS 13 or newer, in English, Polish,
German, Spanish, French, Brazilian Portuguese, Japanese or Simplified Chinese.

It is built from source and is not signed for other Macs yet: [Install](install.md#macos). How the
app is built and tested: [macos/README.md](../macos/README.md). Signing, notarization and the update
feed for a release: [macos.md](macos.md).

## Connect, or keep the plan on this Mac

On the first start, connect to your server with a code from `dayhand pair`: type the server's address
and the code, or open the `dayhand://pair?…` link that `dayhand pair` prints (the Mac hands it to
Dayhand). **Not now** keeps everything on this Mac until you connect; what you add before is sent then.

**Disconnect** forgets the sign-in on this Mac and keeps the plan; `dayhand revoke <deviceId>` ends it
on the server. When the server revokes the Mac, Today says so, and the tasks and waiting changes stay.

A code for **another server** than the one whose plan is on the Mac first asks **Replace the plan on this
Mac?**, with how many tasks, projects and waiting changes would go. When the previous server lacks some of
the tasks, the question says that their only copy is on this Mac. **Cancel** keeps everything. If you
add or change something while the Mac is connecting, nothing is cleared, the Mac stays with the previous
server, and you connect again with a new code.

## The window

A sidebar on the left lists the places: Inbox, **Today**, **All Tasks**, **No Project**, the projects
(with their open counts), **Done and Archived** and **Trash**. The place picked is on the right,
and the selected task opens in a panel along the bottom. Projects need Dayhand server 0.13.0 or later.

- **Shortcuts**: ⌘1 Today, ⌘2 All Tasks, ⌘3 No Project, ⌘4 to ⌘9 the first six projects; ⌥⌘N a new
  project, ⇧⌘M **Move to Project…**, ⌃⌘S folds the sidebar.
- **Projects** in the sidebar: drag them into your order, and drag a task onto a project, No Project or
  Today to move it there. **+** makes a project; its context menu edits, archives or deletes it. Archived
  projects wait under **Archived**. How projects work: [Projects](projects.md).
- **List, Board or Plan**: the switcher in the toolbar (⌃⌘1 Board, ⌃⌘2 Plan, ⌃⌘3 List) shows Today and
  every list place in three ways, and the choice is kept.
- **Search, or add a task** (⌘K) in the middle of the toolbar: what you type narrows every list, and Return
  adds it as a task, with the same date phrases as quick add. Escape clears it.
- **Task menu** for the selected task: **Mark as Done** (⌘↩), **Work on It Now**, **To Today** (⌘T),
  **To Tomorrow** (⇧⌘T), **Another Day…** (⌥⌘T), **Move to Project…** (⇧⌘M) and **Move to Trash** (⌘⌫).
  While you type in a field, ⌘↩ and ⌘⌫ stay with the text.

- **Today**: the date, a strip of the next days (a dot for each open task; click a day to show it in
  Today's place, **Back to Today** or Escape returns), one sentence about the day (how many tasks, how many at a set time, repeating or overdue, and what
  the plan health asks of you), then **Now** with "where I stopped", today's tasks by time and those for
  any time, and done today, folded. **To plan** beside it lists the overdue tasks, the
  ones without a day and the next three days'; in a narrow window the overdue tasks are at the top of Today
  instead. Select one and the round button in the corner moves it to today, tomorrow or another day, or
  archives it (⌘T, ⇧⌘T and ⌥⌘T in the Task menu do the same). One click ticks a task off. The context menu
  makes a task the one you work on now, moves it to another day, archives it or moves it to the trash.
- **Lists**: All Tasks, No Project or a project, their open tasks in sections by day, with search
  in the toolbar.
- **Board**: To do, In progress and Done side by side; drag a card to another column to change its status.
- **Plan**: seven days from today, like the strip of days on Today, or one day, on an hour grid. Tasks with a time are blocks in their
  status's colour with a bar of their project's colour; tasks without a time sit at the top of their day.
  Drag a task from the **Tasks** drawer along the bottom onto an hour to plan it then, or onto a day's top
  for the day without a time.
- **Task panel**: title, status, "working on it now" with the resume note, the day and time (a date
  phrase, **Today**, **Tomorrow**, **No day**, **Remove the time**), the project, the checklist and the note. Links are shown. For repeat and reminder editors and read-only agent work, see
  [Mac app features](../macos/README.md).
- **History** in the task panel: who changed the task (you in the app, you with `dayhand`,
  or an agent by name) and when, each field from its old value to the new one. It comes from the
  server; offline, the last copy stays.
- **Trash**: deleted tasks, newest first, with the day each was deleted and the day it goes for good.
  **Restore** works offline. The server keeps deleted tasks for 30 days.

## Quick add

Quick add is at the top of Today and of a project's list (it adds to that project), in the menu bar,
and in a floating panel from any app with **⌃⌥N** (change the shortcut in Settings). A date phrase at
the end of the line sets the day and time: "Call the accountant fri 2pm", "Pay rent the 1st", "Plan
next week". The line below the field says what was understood; **Keep in title** keeps the words as
text. Without a phrase, the task is for today. The phrases are English in every language
([dates](cli.md#topic-dates)).

## Menu bar

The menu bar icon shows how many tasks are open today, with a warning mark when some are overdue. Its
menu has quick add and today's open tasks to tick off without opening the window. Closing the window
keeps Dayhand in the menu bar, so reminders keep coming.

## Reminders and the morning summary

Reminders and the morning summary are macOS notifications, worked out on the Mac from its copy of the
plan with the same rules as the phone, in the time zone of the server's settings (this Mac's until a
server has sent them). Overdue tasks never ring. The summary is quiet and waits in Notification Center.
A reminder's **Done** completes the task. Dayhand asks for permission when the first reminder is
planned, or from Settings. Editing the summary time and default reminders:
[Mac notification settings](../macos/README.md).

## Language

Dayhand follows the Mac's languages. **Settings → General → Language** picks one of the eight, and the
windows change at once; the menus that come with macOS follow after **Restart Dayhand**.

## Updates

The app has an updater (Sparkle) with its own window and **Settings → Updates**. It works only in a
build signed with the project's release key, and none is published yet: a build you made yourself says
"Updates aren't available in this build" and never checks. Update it by pulling the repository and
building again.

## How it stays in sync

Every change goes into the Mac's database and an outbox at once, so the window never waits for the
network. While the server cannot be reached or is paused, the changes wait in the outbox, and a line in
the window says how many. Task sync and plan-health refresh rules: [Mac sync behavior](../macos/README.md#how-it-works).

| What | Where |
|---|---|
| Tasks and the outbox | `~/Library/Application Support/Dayhand/dayhand.sqlite` |
| The sign-in to the server | the login Keychain, item `io.github.maiarowsky.dayhand` |
| Preferences (shortcut, window, updates, language) | the defaults domain `io.github.maiarowsky.dayhand` |

`DAYHAND_DATA_DIR=<folder>` uses another database (for a second profile or a test),
`DAYHAND_CREDENTIALS=memory` keeps the sign-in until the app quits, and `DAYHAND_LANG=<code>` starts it
in a language without changing Settings.

## Not on the Mac yet

The remaining features are listed in [What is left for parity](macos.md#what-is-left-for-parity-with-the-android-app).
