# Development

## What you need

[Lune](https://lune-org.github.io/docs) on `PATH` (or `LUNE=/path/to/lune`), [Bun](https://bun.sh) and mise. The UI tests also need Tern; `TERN_BIN` overrides where it is.

## Tests

```sh
bun run test:unit          # pure logic, no mise or Tern needed
bun run test:integration   # real mise in a throwaway world (every MISE_*_DIR is a temp folder)
bun run test:ui            # a real, isolated Tern window driven through its control endpoint
bun run test               # all of it
bun run fixtures           # re-record what the installed mise prints
```

The integration and UI suites run mise inside a temp world, and Tern with its own config and daemon. They never touch your tools, your config or your running Tern.

## Pictures

```sh
bun scripts/screenshots.ts          # the animation and the pictures in docs/images
bun scripts/screenshots.ts stills   # the pictures only
```

It records a real, isolated Tern window working on a made-up project. It needs ffmpeg, ImageMagick and a network connection, because it installs a few small tools in a temp folder.

## Layout

| File | What it does |
|---|---|
| `model.luau` | Parses mise output and builds the status bar |
| `store.luau` | Holds state and actions |
| `view.luau` | Builds the screens as plain data |
| `panel.luau`, `panel.css` | Draw the screens |
| `host.luau` | Connects the store and the panel |
| `window.luau` | The window half: commands, status bar, terminals, what may run together |
| `popup.luau` | The status-bar cards |
| `tasks.luau` | Edits task TOML |
| `plan.luau` | Builds the plans shown for review |
| `moments.luau` | Groups the activity by time |

## Where mise's folders are

The plugin never guesses where mise keeps its data. It asks mise (`mise doctor`, `mise config ls`) and shows what mise reports.
