// Regenerates docs/images from a real, isolated Tern window and a throwaway mise world: the animation and the pictures.
// Needs network (installs a few small tools), ffmpeg and ImageMagick. The world lives in DEMO_BASE/projects, so the paths
// in the pictures say nothing about the machine; Tern's own title bar (it shows the account's picture) is cropped away.
//   bun scripts/screenshots.ts          everything
//   bun scripts/screenshots.ts stills   without the animation
import { mkdirSync, rmSync, writeFileSync } from "node:fs";
import { spawnSync } from "node:child_process";
import { tmpdir } from "node:os";
import { join, resolve } from "node:path";
import { TernSession, sleep, IS_WIN } from "../test/ui/harness";
import { MiseWorld } from "../test/support/mise-env";

const HERE = import.meta.dirname;
const out = resolve(HERE, "..", "docs", "images");
const work = resolve(HERE, "..", "target", "demo");
const animate = process.argv[2] !== "stills";
rmSync(work, { recursive: true, force: true });
mkdirSync(out, { recursive: true });
mkdirSync(work, { recursive: true });

function tool(cmd: string, args: string[]) {
  const r = spawnSync(cmd, args, { encoding: "utf8", maxBuffer: 1 << 28 });
  if (r.status !== 0) throw new Error(`${cmd} ${args.slice(0, 6).join(" ")}: ${r.error ?? r.stderr}`);
  return r.stdout;
}

// The world ---------------------------------------------------------------------------------------------------------
// DEMO_BASE must exist; the world is a new child of it and is deleted afterwards.
const w = new MiseWorld(undefined, join(process.env.DEMO_BASE ?? (IS_WIN ? "C:/" : tmpdir()), "projects"));
delete w.env.NO_COLOR;
w.write("cfg/config.toml", '[tools]\nripgrep = "14"\n');
const task = (name: string, description: string, run: string, more = "") =>
  `[tasks.${/^\w+$/.test(name) ? name : JSON.stringify(name)}]\ndescription = "${description}"\n${more}run = ${run.includes("\n") ? `'''\n${run}\n'''` : JSON.stringify(run)}\n`;
const proj = w.project("acme-web", `[tools]
node = "22"
jq = "1.7.1"
fd = "10"

${[
  task("dev", "Start the dev server with live reload", "node scripts/dev.mjs"),
  task("build", "Build the production bundle", "node scripts/build.mjs"),
  task("test", "Run the unit tests", "node --test --test-reporter=spec"),
  task("deploy", "Build, then publish to staging", "set -e\necho \"Publishing $(git rev-parse --short HEAD)\"\nnode scripts/deploy.mjs --env staging", 'depends = ["build", "test"]\n'),
  task("db:migrate", "Apply pending migrations", "node scripts/db.mjs migrate"),
  task("db:reset", "Drop, create and seed", "node scripts/db.mjs reset"),
  task("db:seed", "Load the sample data", "node scripts/db.mjs seed"),
  task("lint:css", "Check the style sheets", "node scripts/lint.mjs css"),
  task("lint:js", "Check the scripts", "node scripts/lint.mjs js"),
  task("docs:build", "Build the documentation", "node scripts/docs.mjs"),
].join("\n")}`);
w.write("acme-web/scripts/build.mjs", `const wait = (ms) => new Promise((r) => setTimeout(r, ms));
for (const [name, kb] of [["index", 4], ["router", 18], ["checkout", 42], ["vendor", 131], ["styles", 12], ["icons", 9]]) {
  await wait(1300);
  console.log("\\x1b[32m✓\\x1b[0m dist/" + name.padEnd(10) + "\\x1b[2m" + String(kb).padStart(4) + " kB\\x1b[0m");
}
console.log("\\x1b[1mBuilt 6 files\\x1b[0m");
`);
w.write("acme-web/test/cart.test.mjs", `import { test } from "node:test";
const wait = (ms) => new Promise((r) => setTimeout(r, ms));
for (const name of ["adds an item", "removes an item", "applies a coupon", "keeps the total in cents", "empties after checkout"]) test("cart " + name, () => wait(2100));
`);
w.trust(w.cfgFile, join(proj, "mise.toml"));
const git = (...args: string[]) => tool("git", ["-C", proj, "-c", "user.name=demo", "-c", "user.email=demo@example.com", "-c", "commit.gpgsign=false", "-c", "core.autocrlf=false", ...args]);
git("init", "-q", "-b", "main");
for (const [file, subject] of [["mise.toml", "Pin the tools with mise"], ["scripts/build.mjs", "Add the build script"], ["test/cart.test.mjs", "Test the cart"]]) { git("add", file); git("commit", "-q", "-m", subject); }
// An older fd is there first, so the "10" request has an update; node and jq stay missing.
for (const spec of ["ripgrep@14", "fd@10.1.0"]) console.log(spec, w.run(["install", spec], proj).status);

// The window --------------------------------------------------------------------------------------------------------
const s = await TernSession.start(resolve(HERE, ".."), { ...w.env }, { cwd: w.root, settings: {
  theme: "Dark", theme_dark: "github", material: "Solid", opacity: 100, font_size: 14, pane_headers: "Never",
  // Not PowerShell 7: it would suggest commands from the history of whoever runs this.
  ...(IS_WIN ? { shell: "powershell.exe" } : {}), widgets: [{ id: "status" }, { id: "spacer" }],
} });
const TOP = 42; // Tern's title bar
const WIDTH = 1120, HEIGHT = 720;
s.ctl(`resize ${WIDTH} ${HEIGHT}`);
const nodes = (sel: string): any[] => s.ctl(`tree ${sel}`).nodes ?? [];
const until = async (what: string, cond: () => boolean, tick: () => Promise<unknown> = () => sleep(400), ms = 90000) => {
  for (const end = Date.now() + ms; Date.now() < end;) { if (cond()) return; await tick(); }
  await s.shot("demo-failed");
  throw new Error(`${what} did not show; bar: ${segments()}`);
};
const segments = () => nodes(".wg-seg").map((n) => n.text).join(" | ");
const btn = (act: string) => `[data-role='mise.btn:${act}']`;
const segment = (name: RegExp) => nodes(".wg-seg").find((n) => name.test(n.text));
// Tern's own notices lie over the panel.
const clear = () => { if (nodes(".tn-bn").length) { s.ctl("inbox"); s.ctl("inbox close"); } };

// Pictures: a dark window with round corners on a soft gradient.
type Rect = [x: number, y: number, width: number, height: number];
function frame(src: string, dest: string, [x, y, width, height]: Rect, pad = 44) {
  const W = width + pad * 2, H = height + pad * 2;
  const rounded = (w: number, h: number, r: number) => ["(", "-size", `${w}x${h}`, "xc:black", "-fill", "white", "-draw", `roundrectangle 0,0,${w - 1},${h - 1},${r},${r}`, ")"];
  tool("magick", [
    "(", "-size", `${W}x${H}`, "-define", "gradient:angle=125", "gradient:#2b4c9b-#6b3fa0", ")",
    "(", "(", src, "-crop", `${width}x${height}+${x}+${y}`, "+repage", ")", ...rounded(width, height, 12), "-alpha", "off", "-compose", "CopyOpacity", "-composite",
    "(", "+clone", "-background", "black", "-shadow", "55x18+0+12", ")", "+swap", "-background", "none", "-compose", "over", "-layers", "merge", "+repage", ")",
    "-gravity", "center", "-geometry", "+0+6", "-compose", "over", "-composite",
    ...rounded(W, H, 18), "-alpha", "off", "-compose", "CopyOpacity", "-composite", "-strip", dest,
  ]);
  console.log("wrote", dest);
}
const still = async (name: string, rect: Rect) => { clear(); await sleep(300); frame(await s.shot(name), join(out, name + ".png"), rect); };
const rectOf = (sel: string) => nodes(sel)[0].rect.map(Math.round) as Rect;

// The animation: what the window shows, frame by frame, and where the pointer is ------------------------------------
type Frame = { png: string; ms: number; x: number; y: number };
const frames: Frame[] = [];
const pointer = { x: 620, y: 300 };
const snap = async (ms?: number) => {
  const t = Date.now();
  const png = await s.shot(`demo-${String(frames.length).padStart(4, "0")}`);
  frames.push({ png, ms: ms ?? Math.max(60, Date.now() - t), ...pointer });
};
const film = async (ms: number) => { for (const end = Date.now() + ms; Date.now() < end;) await snap(); };
const hold = (ms: number) => { frames[frames.length - 1].ms += ms; };
const point = async (x: number, y: number) => {
  const from = { ...pointer }, last = frames[frames.length - 1];
  for (let i = 1; i <= 8; i++) {
    const t = i / 8, e = t * t * (3 - 2 * t);
    pointer.x = from.x + (x - from.x) * e;
    pointer.y = from.y + (y - from.y) * e;
    frames.push({ png: last.png, ms: 45, ...pointer });
  }
  hold(180);
};
const press = async (node: any) => {
  const [x, y, width, height] = node.rect;
  const cx = Math.round(x + width / 2), cy = Math.round(y + height / 2);
  if (frames.length) await point(cx, cy); // only while filming
  s.ctl(`click ${cx} ${cy}`);
};
const type = async (text: string) => { for (const c of text) { s.ctl(c === " " ? "key space" : `type "${c}"`); await snap(c === " " ? 60 : 90); } };
// A pointer left on the bar opens Tern's own list of segments over the picture.
const away = async (x = 620, y = 300) => { s.ctl(`move ${x} ${y}`); if (frames.length) await point(x, y); };

async function story() {
  await snap(900);
  await type("cd acme-web");
  s.ctl("key enter");
  await until("the bar", () => /2 missing.*update.*tasks/.test(segments()), () => snap());
  await film(300);
  await type("git log --oneline");
  s.ctl("key enter");
  await film(500); hold(1200);
  await press(segment(/missing/));
  await until("the card", () => nodes(`[data-role='mise.popup'] ${btn("install")}`).length > 0, () => snap());
  await film(300); hold(1500);
  await press(nodes(`[data-role='mise.popup'] ${btn("install")}`)[0]);
  await away();
  await until("the tools", () => !/missing|Install/.test(segments()), () => snap());
  clear();
  await film(300); hold(1100);
  for (const name of ["test", "build"]) {
    await press(segment(/tasks/));
    await until("the tasks card", () => nodes("[data-role='mise.popup'] input").length > 0, () => snap());
    await film(250); hold(500);
    await type(name);
    hold(450);
    await away(); // before Enter: the card closes and would leave the pointer on the bar
    s.ctl("key enter");
    await film(500);
  }
  await until("both", () => /2 running/.test(segments()), () => snap());
  await press(segment(/2 running/));
  await until("the running card", () => nodes("[data-role='mise.popup'] [data-role='mise.job']").length === 2, () => snap());
  await film(2200);
  const jobsTop = Math.round(Math.max(...nodes(".tn-pane").map((n) => n.rect[1])));
  await still("running", [0, jobsTop, WIDTH, HEIGHT - jobsTop]); // the two jobs and the bar, without the idle terminal above
  await until("both done", () => !/running|test|build/.test(segments()), () => snap());
  await film(300); hold(1000);
  if (nodes("[data-role='mise.popup']").length) s.ctl("key escape");
  await press(segment(/tasks/));
  await until("the tasks card", () => nodes(`[data-role='mise.popup'] ${btn("panel=tasks")}`).length > 0, () => snap());
  await film(250); hold(600);
  await press(nodes(`[data-role='mise.popup'] ${btn("panel=tasks")}`)[0]);
  await until("the panel", () => nodes("[data-role='mise.task:deploy']").length > 0, () => snap());
  clear();
  await away(300, 330);
  await film(500); hold(2600);
}

// Frames whose picture and pointer are the same become one; a pause longer than 2 s is cut.
function encode(dest: string) {
  const arrow = "M 0,0 L 0,17 L 4,13.4 L 6.6,19.4 L 9.4,18.2 L 6.8,12.4 L 12,12 Z";
  const list: string[] = [];
  let last = "", held = 0;
  const flush = () => { if (last) list.push(`file '${last}'`, `duration ${(Math.min(held, 3200) / 1000).toFixed(3)}`); };
  let before = "";
  frames.forEach((f, i) => {
    const key = `${tool("magick", ["identify", "-format", "%#", f.png])} ${Math.round(f.x)} ${Math.round(f.y)}`;
    if (key === before) { held += f.ms; return; }
    flush();
    before = key; held = f.ms;
    last = join(work, `f${String(i).padStart(4, "0")}.png`).replaceAll("\\", "/");
    tool("magick", [f.png, "-crop", `${WIDTH}x${HEIGHT - TOP}+0+${TOP}`, "+repage", "-fill", "white", "-stroke", "black", "-strokewidth", "1",
      "-draw", `translate ${f.x.toFixed(1)},${(f.y - TOP).toFixed(1)} path '${arrow}'`, "-alpha", "off", `PNG24:${last}`]); // one pixel format: a change makes ffmpeg drop the palette
  });
  flush();
  list.push(`file '${last}'`);
  writeFileSync(join(work, "list.txt"), list.join("\n"));
  tool("ffmpeg", ["-y", "-v", "error", "-f", "concat", "-safe", "0", "-i", join(work, "list.txt"), "-vf",
    "split[a][b];[a]palettegen=max_colors=256:stats_mode=full[p];[b][p]paletteuse=dither=none:diff_mode=rectangle", "-fps_mode", "vfr", "-loop", "0", dest]);
  console.log("wrote", dest, list.length / 2 | 0, "frames");
}

try {
  await until("the shell", () => s.ctl("state").focused?.prompt === true || segments() !== "");
  s.ctl('type "cd acme-web"'); s.ctl("key enter");
  await until("the bar", () => /2 missing.*update.*tasks/.test(segments()));
  await press(segment(/missing/));
  await sleep(1000);
  const card = rectOf("[data-role='mise.popup']");
  await still("bar", [0, card[1] - 36, 480, HEIGHT - card[1] + 36]);
  s.ctl("key escape");
  await away();

  s.run("plugin.mise.open");
  await until("the panel", () => nodes("[data-role^='mise.btn:go=tasks']").length > 0);
  // The notice about variables saved for this machine's user has no place in a picture.
  if (nodes(btn("drift.hide")).length) { s.ctl(`click ${btn("drift.hide")}`); await sleep(500); }
  const [px] = rectOf("[data-role='mise.root']");
  const PANEL: Rect = [px, TOP, WIDTH - px, 600];
  s.ctl("hover [data-role='mise.screen']"); // away from the rows: a tooltip would cover them
  await sleep(1500);
  await still("home", PANEL);

  s.ctl(`click ${btn("tab=tasks")}`);
  await sleep(1000);
  s.ctl("click [data-role='mise.task:deploy']");
  await sleep(800);
  await still("tasks", PANEL);

  s.ctl(`click ${btn("task.new")}`);
  await sleep(1000);
  for (const c of ['type "release"', "key tab", 'type "node scripts/build.mjs"', "key enter", 'type "node scripts/publish.mjs --tag latest"', "key tab", 'type "Tag and publish a release"']) { s.ctl(c); await sleep(350); }
  s.ctl(`click ${btn("taskform.source")}`);
  await sleep(900);
  await still("task-editor", rectOf(".dialog"));

  if (animate) {
    s.ctl("key escape");
    await sleep(500);
    s.ctl("close");
    await until("the terminal alone", () => nodes("[data-role='mise.root']").length === 0);
    s.ctl('type "cd ..; clear"'); s.ctl("key enter");
    await until("a bar without the project", () => !/missing/.test(segments()));
    await sleep(800);
    await story();
    encode(join(out, "demo.gif"));
  }
} finally {
  await s.stop();
  w.cleanup();
}
