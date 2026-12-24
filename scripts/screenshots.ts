// Regenerates docs/images/*.png from a real, isolated Tern window and a throwaway mise world.
// Needs network (installs a few small tools). The world lives in a new folder under DEMO_BASE so the
// paths in the pictures say nothing about the machine; the rest of the window (terminal, avatar) is cropped away.
import { mkdirSync } from "node:fs";
import { spawnSync } from "node:child_process";
import { tmpdir } from "node:os";
import { join, resolve } from "node:path";
import { TernSession, sleep, IS_WIN } from "../test/ui/harness";
import { MiseWorld } from "../test/support/mise-env";

const out = resolve(import.meta.dir, "..", "docs", "images");
mkdirSync(out, { recursive: true });
// DEMO_BASE (default: the temp folder) must exist; the world is a new child of it and is deleted afterwards.
const root = join(process.env.DEMO_BASE ?? tmpdir(), "projects");
const w = new MiseWorld(undefined, root);

w.write("cfg/config.toml", '[tools]\nripgrep = "14"\nbat = "0.24.0"\n');
const proj = w.project("acme-web", `[tools]
node = "22"
jq = "1.6"
fd = "10"

[env]
NODE_ENV = "development"

[tasks.dev]
description = "Start the dev server with live reload"
run = "bun run dev"

[tasks.build]
description = "Build the production bundle"
depends = ["lint"]
run = "bun run build"

[tasks.lint]
description = "Check style and types"
run = "bun run lint"

[tasks.test]
description = "Run the unit and integration tests"
depends = ["lint"]
run = "bun test"
quiet = true

[tasks.deploy]
description = "Build, then publish to staging"
depends = ["build", "test"]
run = '''
set -e
echo "Publishing $(git rev-parse --short HEAD)"
bun run deploy --env staging
'''
`);
w.trust(w.cfgFile, join(proj, "mise.toml"));
// An older fd is installed first so the "10" request shows an update.
for (const spec of ["ripgrep@14", "fd@10.1.0", "jq@1.6"]) console.log(spec, w.run(["install", spec], proj).status);

const s = await TernSession.start(resolve(import.meta.dir, ".."), { ...w.env }, { cwd: proj, settings: { widgets: [{ id: "status" }, { id: "spacer" }, { id: "clock" }] } });
type Rect = [x: number, y: number, width: number, height: number];
// The window is 1280x800 with the plugin pane on the right.
const PANE: Rect = [440, 42, 832, 730];
const crop = (src: string, dest: string, [x, y, width, height]: Rect) => {
  if (IS_WIN) {
    const ps = `Add-Type -AssemblyName System.Drawing; $i=[System.Drawing.Bitmap]::FromFile('${src}'); $r=New-Object System.Drawing.Rectangle ${x},${y},${width},${height}; $c=$i.Clone($r,$i.PixelFormat); $c.Save('${dest}'); $c.Dispose(); $i.Dispose()`;
    spawnSync("powershell.exe", ["-NoProfile", "-Command", ps], { stdio: "inherit" });
  } else {
    spawnSync("sips", ["-c", String(height), String(width), "--cropOffset", String(y), String(x), src, "--out", dest], { stdio: "inherit" });
  }
};
const shot = async (name: string, rect = PANE) => {
  await until("a window without notices of Tern itself", () => !nodes("*").some((n) => /^Update ready/.test(n.text ?? "")));
  crop(await s.shot(name), join(out, name + ".png"), rect);
  console.log("wrote", join(out, name + ".png"));
};
const nodes = (sel: string): any[] => s.ctl(`tree ${sel}`).nodes ?? [];
const click = async (act: string) => { s.ctl(`click [data-role='mise.btn:${act}']`); await sleep(1200); };
const segment = async (name: RegExp) => {
  const [x, y, width, height] = nodes(".wg-seg").find((n) => name.test(n.text)).rect;
  s.ctl(`click ${Math.round(x + width / 2)} ${Math.round(y + height / 2)}`);
  await sleep(1200);
};
const until = async (what: string, cond: () => boolean) => {
  for (let i = 0; i < 120; i++) { if (cond()) return; await sleep(500); }
  throw new Error(`${what} did not show`);
};
try {
  await until("the update in the bar", () => nodes(".wg-seg").some((n) => /update/.test(n.text)));
  await segment(/local/);
  // The card and the segments under it; the prompt above names the machine's user.
  const [x, y, width, height] = nodes("[data-role='mise.popup']")[0].rect;
  await shot("bar", [Math.max(0, Math.round(x) - 12), Math.round(y) - 12, Math.round(width) + 24, 800 - Math.round(y) + 12]);
  s.ctl("key escape");
  s.run("plugin.mise.open");
  await until("the project screen", () => nodes("[data-role^='mise.btn:go=tasks']").length > 0);
  if (nodes("[data-role='mise.btn:drift.hide']").length) await click("drift.hide");
  // Where the bar was clicked is over a row now: its tooltip would show the machine's paths.
  s.ctl("hover [data-role='mise.screen']");
  await sleep(1500);
  await shot("home");
  await click("tab=tools");
  await shot("tools");
  await click("tab=tasks");
  s.ctl("click [data-role='mise.task:deploy']");
  await sleep(1500);
  await shot("tasks");
  await click("task.new");
  for (const c of ['type "release"', "key tab", 'type "bun run build"', "key enter", 'type "bun run publish --tag latest"', "key tab", 'type "Tag and publish a release"']) { s.ctl(c); await sleep(350); }
  await click("taskform.source");
  const box = nodes(".dialog")[0].rect;
  await shot("task-editor", [box[0], box[1], box[2], box[3]].map(Math.round) as Rect);
} finally {
  await s.stop();
  w.cleanup();
}
