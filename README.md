# mise for Tern

[mise](https://mise.jdx.dev) inside [Tern](https://tern.so): the status bar says what the folder in front of you needs, and a native panel shows its tools and tasks. Install what is missing, upgrade, add and remove tools, run tasks, and create or edit them without leaving the terminal.

<p align="center">
  <img src="docs/images/home.png" alt="The project screen: what is missing, what has an update, the tasks to run and the tools of the folder" width="49%">
  <img src="docs/images/tasks.png" alt="Tasks: the list and the selected task with its TOML source and actions" width="49%">
</p>

## Install

```sh
tern plugin install github.com/gabrielmoreira/mise-tern-plugin
```

Then run **mise: Open** from the command palette (`Ctrl/Cmd+Shift+P`), or click **Open mise** in a status-bar card. The panel opens beside the focused terminal and follows it: change folder in that terminal and the panel shows that folder.

Update with the same command plus `--force`.

Requirements: Tern 1.0 or newer and mise, on Windows or macOS. The plugin finds mise by itself (PATH, the usual install locations, `MISE_*` overrides) and lets you pick a binary if it cannot.

## In the status bar

<img src="docs/images/bar.png" alt="Segments for the folder in focus, and the card one of them opens" width="42%" align="right">

One segment is always there: the tools of the folder in the selected tab. The others exist only while they have something to say:

- **missing**: tools the folder asks for that are not installed. The card has **Install all**.
- **updates**: newer versions, global tools included.
- **tasks**: type to find one, Enter runs it.
- **running**: what runs now. One job shows its name and how long it has been running, and takes you to its terminal. Several show how many run and wait, and open a list with the folder of each.

Click a segment to open its card. Every card says which folder it is about and has **Open mise** in the corner. In **Settings › Status bar** choose what the fixed counter counts (local, global, mixed or merged), counts or tool names, which segments may appear, and whether they are separate, a single segment, or Tern widgets you place yourself.

The numbers come from Tern's status line, so the bar needs its *Status* item (Tern shows it by default).

<br clear="right">

## The panel

**Home** is about the folder: its tools, their updates and its tasks. Tools from a `mise.toml` in a parent folder count as the folder's. What the global config misses or can update is on a line of its own. The search finds both.

**Tools**
- **Merged** (what mise resolves here), **Local** and **Global**. What is missing comes first, then what this folder asks for, then the rest, folded.
- Open a row to see what is requested, by which file, where it is installed, and what you can do with it.

**Tasks**
- Every task mise knows for the folder. Pick one with a click, or with the arrows and Enter; type its arguments, if any, and Enter runs it.
- **All**, **Local** and **Global** are one click away. **Groups** lists the prefixes (`lint:`, `deploy:`): type to find some, tick the ones you want, or press Enter to see only what you found.
- **New task** and **Edit** use a form. Fill in what you need and leave the rest empty; only the fields you fill are written. **Source** shows the exact TOML.
- Editing rewrites only the lines you changed. Comments, other keys and neighbouring tasks stay as they are.

**Config** lists the files that apply here, nearest first. **Activity** lists what you ran and how it ended. **Settings** has the status bar, where changes run, how often to look for updates, and mise's own settings.

The arrows, Enter and Escape work everywhere, and typing goes to the search.

## Changes run in a real terminal

Tasks, installs, upgrades and removals run in a terminal below, with colours, progress bars and prompts, and stay there for you to scroll back. Several run at once: tasks never wait, and installs and upgrades of different tools run in parallel. Changes that write a config file go one at a time, because mise can lose edits when two of them write the same file; the next one starts by itself. In Settings you can send them to a new tab, or keep the output inside the panel; you can hide that dialog and the command goes on. **Show**, in the panel or in the status-bar card, brings it back.

## What you see before anything changes

**Install** runs at once: it only fetches versions your config already asks for. Everything that edits a file, upgrades or deletes shows first the exact command, or the exact lines of TOML, and a dry run when mise offers one. A name ending in "…" means there is a step before it happens. Task files are read back by mise after a write; if mise cannot read the result, the file is restored.

<p align="center">
  <img src="docs/images/task-editor.png" alt="New task dialog with a multi-line command and its source" width="55%">
</p>

## Where mise's folders are

The plugin never guesses where mise keeps its data. It asks mise (`mise doctor`, `mise config ls`) and shows what mise reports. If your user environment sets `MISE_*` or `XDG_*` variables that the running Tern was started without, a banner tells you which ones differ and that a restart of Tern picks them up.

## Develop

```sh
bun run test:unit          # pure logic, no mise or Tern needed
bun run test:integration   # real mise in a throwaway world (every MISE_*_DIR is a temp folder)
bun run test:ui            # a real, isolated Tern window driven through its control endpoint
bun run test               # all of it
bun run fixtures           # re-record what the installed mise prints
```

You need [Lune](https://lune-org.github.io/docs) on `PATH` (or `LUNE=/path/to/lune`), [Bun](https://bun.sh), mise, and for the UI tests Tern (`TERN_BIN` overrides where it is). The integration and UI suites run mise inside a temp world and Tern with its own config and daemon, so they never touch your tools, your config or your running Tern.

`bun scripts/screenshots.ts` regenerates the pictures above from a throwaway world.

Layout: `model.luau` parses mise output and builds the status bar, `store.luau` holds state and actions, `view.luau` builds the screens as plain data, `panel.luau` and `panel.css` draw them, `host.luau` connects the two. `window.luau` is the window half (commands, status bar, terminals, what may run together) and `popup.luau` its cards. `tasks.luau` edits task TOML, `plan.luau` builds the reviewed plans, `moments.luau` groups the activity by time.

## Known limits

- The panel is a block, not a sidebar item.
- Tool requests are changed through mise (`mise use`, `mise unuse`); there is no per-tool TOML editor. Task TOML is edited directly.
- A task whose command is several array entries, an inline table, or a multi-line string with a line-ending backslash is shown but not editable in the form; use **Open file**.
- At most three terminals stand side by side in a tab; the next one opens in a tab of its own.

## License

MIT
