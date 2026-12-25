# mise for Tern

**Open a folder and see which tools it needs. Install them, and run its tasks, without leaving the terminal.**

This plugin puts [mise](https://mise.jdx.dev) in the status bar of [Tern](https://tern.so), with a panel for when you want the details.

<p align="center">
  <img src="docs/images/demo.gif" alt="A project opens with two tools missing. One click installs them in a terminal, then the tests and the build run side by side, and the panel opens on the tasks." width="100%">
</p>

## Try it

You need Tern 1.0 or newer and mise, on Windows or macOS.

```sh
tern plugin install github.com/gabrielmoreira/mise-tern-plugin
```

Go to any folder that has a `mise.toml` and look at the status bar. For the panel, run **mise: Open** from the command palette (`Ctrl/Cmd+Shift+P`).

To update, run the same command with `--force`.

## See what a folder needs

<img src="docs/images/bar.png" alt="Status bar with 3 local tools, 2 missing, 1 update and 10 tasks. The card above it lists jq and node, with an Install all button." width="46%" align="right">

You clone a project and it wants a Node version you don't have. The status bar tells you, and **Install all** gets it.

The bar follows the selected tab. It always shows how many tools the folder has. Missing tools, updates, tasks and running jobs appear only when there are some.

Click any of them to open its card.

<br clear="right">

## Run tasks side by side

Click **tasks**, type a few letters, press Enter. The task runs in a real terminal, with its colours, progress bars and prompts, and the output stays there for you to scroll back.

Start another one without waiting. The bar counts what is running, and its card takes you to each terminal or stops the job.

<p align="center">
  <img src="docs/images/running.png" alt="Tests and a build running in two terminals. The Running now card lists both, with a button to show or stop each one." width="100%">
</p>

## Get the whole picture

The panel opens beside your terminal and follows it. Change folder there, and the panel changes too.

<p align="center">
  <img src="docs/images/home.png" alt="Project: the tools of the folder, two of them missing and one with an update, and buttons to run its tasks" width="49%">
  <img src="docs/images/tasks.png" alt="Tasks: the list, and the selected task with its arguments, what it runs after and its TOML" width="49%">
</p>

- **Project** has the folder's tools, updates and tasks on one page.
- **Tools** shows what mise resolves here, and which file asks for each version. Add, upgrade or remove tools, for this folder or globally.
- **Tasks** lists every task you can run here. Filter by group, such as `db:` or `lint:`, and pass arguments before running.
- **Config files** lists the files that apply to the folder, nearest first.
- **Activity** keeps what you ran and how it ended.

You can use all of it from the keyboard: arrows to move, Enter to run, Escape to go back, and just type to search.

## Write a task without writing TOML

<img src="docs/images/task-editor.png" alt="New task form with a name, a command of two lines and a description. The TOML it will write is shown below." width="46%" align="right">

Fill in a name and a command, and leave the rest empty. **Source** shows the exact TOML it will write.

Editing changes only the lines you touched. Your comments, other keys and other tasks stay as they are.

<br clear="right">

## Know what will change first

Installing a missing tool starts right away, because your config already asks for it.

Before anything edits a file, upgrades or deletes, you see the exact command or the exact lines, with a dry run when mise has one. If mise cannot read a task file after an edit, the plugin restores it.

## Make it yours

In **Settings** you choose:

- **What the bar shows:** which items may appear, counts or tool names, local or global tools, and one item or several.
- **Where terminals open:** below the current one, or in a new tab.
- **Where changes run:** installs, upgrades and removals can run in a terminal or inside the panel. Tasks always get a terminal.
- **How often to look for updates.**

## If something looks off

- **The bar is empty.** The plugin uses Tern's *Status* item. Tern shows it by default, so check that it was not removed.
- **mise is not found.** The plugin looks on `PATH`, in the usual install folders and at your `MISE_*` variables. If it still cannot find mise, choose the binary in the panel.
- **The panel says your variables differ.** Tern was started before you changed a `MISE_*` or `XDG_*` variable. Restart Tern to pick it up.

## Good to know

- Changes to config files run one at a time, so that two commands never write the same file. Tasks do not wait for each other.
- At most three terminals sit side by side in a tab. The next one opens in a new tab.
- The task form cannot edit a command written as a list of several entries, as an inline table, or as a multi-line string with a backslash at the end of a line. **Open file** takes you to it.
- For tools, the plugin runs `mise use` and `mise unuse`. It has no editor for the options of a single tool.

## Contributing

[docs/development.md](docs/development.md) explains how to run the tests, how the code is laid out and how to regenerate these pictures.

## License

[MIT](LICENSE)
