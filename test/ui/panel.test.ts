// The panel, the bar and the terminals in a real, isolated Tern window against a real mise in a throwaway world.
import { afterAll, beforeAll, describe, expect, test } from "bun:test";
import { readFileSync, existsSync } from "node:fs";
import { join, resolve } from "node:path";
import { TernSession, sleep, IS_WIN } from "./harness";
import { MiseWorld } from "../support/mise-env";

let w: MiseWorld;
let s: TernSession;
let proj: string;

const btn = (act: string) => `[data-role='mise.btn:${act}']`;
// Tern's own notice of a finished command stays over the panel's header and would take the click.
const click = (act: string) => { if (nodes(".tn-bn").length) { s.ctl("inbox"); s.ctl("inbox close"); } const r = s.ctl(`click ${btn(act)}`); if (!r.ok) throw new Error(`click ${act}: ${JSON.stringify(r)}`); };
// The panel redraws after each input; give it a beat so the next key lands in the right field.
const typeText = async (t: string) => { s.ctl(`type "${t.replace(/"/g, "\\\"")}"`); await sleep(350); };
const key = async (k: string) => { s.ctl(`key ${k}`); await sleep(350); };
const nodes = (sel: string): any[] => s.ctl(`tree ${sel}`).nodes ?? [];
// A node's own text is cut after some 200 characters, so the texts of what is inside it are read instead.
const textOf = (sel: string) => nodes(sel + " *").map((n) => n.text ?? "").join("\n");
const body = () => textOf("[data-role='mise.main']");
const dialog = () => textOf(".dialog");
const segments = () => nodes(".wg-seg").map((n) => n.text);
const panes = () => s.ctl("state").tabs.reduce((a: number, t: any) => a + t.panes, 0);
const toml = () => readFileSync(join(proj, "mise.toml"), "utf8");
async function until(cond: () => boolean, ms = 15000, what = "condition") {
  const end = Date.now() + ms;
  while (Date.now() < end) { if (cond()) return; await sleep(250); }
  await s.shot("failed-" + what.replace(/\W+/g, "-")); // what the window showed when it gave up
  throw new Error(`${what} not met in ${ms} ms\nbar: ${segments().join(" | ")}\ndialog: ${dialog().slice(0, 300)}\npanel: ${body().slice(0, 600)}`);
}
async function clickSegment(name: RegExp) {
  await until(() => nodes(".wg-seg").some((n) => name.test(n.text)), 15000, `segment ${name}`);
  const [x, y, width, height] = nodes(".wg-seg").find((n) => name.test(n.text)).rect;
  s.ctl(`click ${Math.round(x + width / 2)} ${Math.round(y + height / 2)}`);
  await sleep(700);
}
const openTab = async (t: string) => { click(`tab=${t}`); await sleep(500); };

const wait8 = IS_WIN ? "powershell -NoProfile -Command Start-Sleep 8" : "sleep 8";

beforeAll(async () => {
  w = new MiseWorld();
  proj = w.project("app", `[tools]
jq = "1.7.1"

[tasks.build]
description = "Build the app"
run = "echo built-by-task"

[tasks.wait-one]
run = "${wait8}"

[tasks.wait-two]
run = "${wait8}"

[tasks."lint:css"]
run = "echo css"

[tasks."lint:js"]
run = "echo js"

[tasks."deploy:web"]
run = "echo web"
`);
  w.trust(join(proj, "mise.toml"));
  s = await TernSession.start(resolve("."), { ...w.env }, { cwd: proj, settings: { widgets: [{ id: "status" }, { id: "spacer" }, { id: "clock" }] } });
  await sleep(2000);
}, 90000);

afterAll(async () => {
  if (process.env.UI_LOGS) console.log(s?.logs().split("\n").filter((l) => /panic|ERROR|WARN.*plugin|mise/i.test(l)).slice(-40).join("\n"));
  await s?.stop();
  w?.cleanup();
});

describe("the bar", () => {
  test("says what the folder in focus has, one segment each", async () => {
    await until(() => segments().includes("1 missing") && segments().includes("6 tasks"), 30000, "segments");
    expect(segments()[0]).toBe("1 local");
  }, 40000);

  test("a segment opens its card, whole: head, rows and foot", async () => {
    await clickSegment(/missing/);
    await until(() => /1 missing.*Install all.*jq.*1\.7\.1.*Open mise/s.test(textOf("[data-role='mise.popup']")), 8000, "card of missing tools");
    await s.shot("card-missing");
    await clickSegment(/tasks/);
    await until(() => /Run a task.*build.*Build the app.*wait-one/s.test(textOf("[data-role='mise.popup']")), 8000, "card of tasks");
    await key("escape");
    await until(() => nodes("[data-role='mise.popup']").length === 0, 5000, "card closed by Escape");
  }, 40000);

  test("Install all runs in a real terminal and the bar follows", async () => {
    const before = panes();
    await clickSegment(/missing/);
    click("install");
    await until(() => panes() === before + 1, 10000, "a terminal below");
    await until(() => existsSync(join(w.env.MISE_INSTALLS_DIR, "jq", "1.7.1")), 90000, "jq installed");
    await until(() => !segments().some((t) => /missing|running|Install/.test(t)), 30000, "nothing missing in the bar");
  }, 140000);

  test("two tasks run at the same time, each in its terminal", async () => {
    for (const name of ["wait-one", "wait-two"]) {
      await clickSegment(/tasks/);
      await typeText(name);
      await key("enter");
      await sleep(600);
    }
    await until(() => segments().includes("2 running"), 10000, "2 running");
    await s.shot("two-running");
    await until(() => !segments().some((t) => /running|wait/.test(t)), 40000, "both done");
  }, 90000);
});

describe("the panel", () => {
  test("opens on the folder: counts, tasks to run and its tools", async () => {
    s.run("plugin.mise.open");
    await until(() => /app/.test(body()) && /Tools in this folder/.test(body()) && /1\.7\.1/.test(body()), 30000, "project page");
    if (nodes(btn("drift.hide")).length) click("drift.hide");
    expect(nodes("[data-role^='mise.btn:go=tasks']").length).toBeGreaterThan(0);
    await s.shot("panel-home");
  }, 40000);

  test("mise: Tasks switches the panel that is already open", async () => {
    s.run("plugin.mise.tasks");
    await until(() => nodes("[data-role='mise.screen']")[0]?.text === "Tasks", 8000, "Tasks screen");
    expect(nodes("[data-role='mise.root']").length).toBe(1);
  });

  test("every screen draws", async () => {
    for (const [tab, seen] of [["tools", /Folder and global/], ["config", /mise\.toml/], ["activity", /Install jq/], ["settings", /Fixed counter/]] as const) {
      await openTab(tab);
      await until(() => seen.test(body()), 15000, `screen ${tab}`);
    }
  });

  test("search: fast typing keeps every letter; a miss says so; Escape clears", async () => {
    await openTab("tools");
    for (const c of "nothinglikethis") s.ctl(`key ${c}`);
    await until(() => /No tool matches|Nothing matches/.test(body()), 8000, "a miss");
    expect(nodes(".dv input, .dv textarea")[0].value).toBe("nothinglikethis");
    await key("escape");
    await until(() => /jq/.test(body()), 8000, "list back");
  });

  test("arrows and Enter open a row with its details", async () => {
    await key("down");
    await key("enter");
    await until(() => /Installed at/.test(body()) && nodes("[data-role^='mise.btn:remove.open']").length === 1, 8000, "details");
  });

  test("Add shows the command before anything runs", async () => {
    click("add");
    await until(() => /Add a tool/.test(dialog()), 8000, "add dialog");
    await typeText("bat@0.24");
    await until(() => /use bat@0\.24/.test(dialog()), 8000, "the command");
    expect(toml()).not.toContain("bat");
    await s.shot("dialog-add");
    await key("escape");
    await until(() => dialog() === "", 8000, "dialog closed");
    expect(toml()).not.toContain("bat");
  });
});

describe("tasks", () => {
  test("New task: fields by keyboard, a reviewed plan, only then the file", async () => {
    await openTab("tasks");
    click("task.new");
    await until(() => /New task/.test(dialog()), 8000, "form");
    await typeText("hello");
    await key("tab");
    await typeText("echo hello-from-ui");
    await key("enter"); // a line break inside the command, not a submit
    await typeText("echo second-line");
    await key("tab");
    await typeText("Says hello");
    click("taskform.submit");
    await until(() => dialog().includes("[tasks.hello]") && dialog().includes("echo second-line"), 8000, "plan with the lines");
    expect(toml()).not.toContain("tasks.hello");
    await s.shot("task-new-plan");
    click("plan.run");
    await until(() => toml().includes("[tasks.hello]"), 30000, "written");
    expect(toml()).toContain("echo second-line");
    expect(toml()).toContain("[tasks.build]");
    await until(() => dialog() === "" && /Says hello/.test(body()), 20000, "listed");
  }, 80000);

  test("Edit changes one line and keeps the rest", async () => {
    s.ctl("click [data-role='mise.task:hello']");
    await until(() => nodes(btn("task.edit=hello")).length > 0, 8000, "edit button");
    click("task.edit=hello");
    await until(() => /Edit hello/.test(dialog()), 8000, "form");
    await key("tab"); // from the command to the description
    await key("cmd+a");
    await typeText("Greets people");
    click("taskform.submit");
    await until(() => dialog().includes("Greets people") && dialog().includes("Says hello"), 8000, "diff");
    click("plan.run");
    await until(() => toml().includes('description = "Greets people"'), 30000, "saved");
    expect(toml()).toContain('run = "echo built-by-task"');
    await until(() => dialog() === "", 8000, "dialog closed");
  }, 60000);

  test("Delete asks twice and removes only that task", async () => {
    await until(() => nodes(btn("task.delete=hello")).length > 0, 10000, "delete button");
    click("task.delete=hello");
    await until(() => /Delete task hello/.test(dialog()), 8000, "plan");
    click("plan.run");
    await until(() => /cannot be undone/i.test(dialog()), 8000, "second question");
    expect(toml()).toContain("tasks.hello");
    click("plan.run");
    await until(() => !toml().includes("tasks.hello"), 30000, "deleted");
    expect(toml()).toContain("[tasks.build]");
  }, 60000);
});

describe("groups of tasks", () => {
  const groups = () => nodes(".menu-items .btn .lbl").map((n) => n.text);
  const press = (role: string) => { const r = s.ctl(`click [data-role='${role}']`); if (!r.ok) throw new Error(`click ${role}: ${JSON.stringify(r)}`); };
  const openGroups = async () => { const r = s.ctl("click .chips .menu-root > .btn"); if (!r.ok) throw new Error(JSON.stringify(r)); await sleep(400); };

  test("none, then two ticks, with the menu open all the time", async () => {
    await openGroups();
    expect(groups()).toEqual(["No prefix", "deploy", "lint"]);
    await s.shot("groups-menu");
    press("mise.menu:hide");
    await until(() => /No group is ticked/.test(body()), 8000, "none");
    click("task.toggle=lint:");
    click("task.toggle=deploy:");
    await until(() => /lint:css/.test(body()) && /deploy:web/.test(body()) && !/wait-one/.test(body()), 8000, "two groups");
    expect(groups().length).toBe(3);
    press("mise.menu:show");
    await until(() => /wait-one/.test(body()), 8000, "all again");
  }, 40000);

  test("typing finds groups, Enter shows only those, Escape closes", async () => {
    await typeText("lin");
    expect(groups()).toEqual(["lint"]);
    await key("enter");
    await until(() => /lint:css/.test(body()) && !/deploy:web|wait-one/.test(body()), 8000, "only lint");
    expect(groups()).toEqual([]);
    await s.shot("groups-only-lint");
    await openGroups();
    await typeText("zzz");
    expect(textOf(".menu-items")).toContain("No match");
    await key("escape");
    expect(nodes(".menu-items").length).toBe(0);
    expect(body()).toMatch(/lint:css/);
    click("task.filter=all");
    await until(() => /wait-one/.test(body()), 8000, "all");
  }, 40000);
});

describe("settings", () => {
  test("change the bar at once", async () => {
    await until(() => dialog() === "", 8000, "no dialog");
    await openTab("settings");
    await until(() => segments().length >= 2, 20000, "separate segments");
    click("option=layout:combined");
    await until(() => segments().length === 1 && /·/.test(segments()[0]), 10000, "one segment");
    click("option=layout:separate");
    await until(() => segments().length >= 2, 10000, "separate again");
  }, 60000);
});

test("Remove runs in a terminal and leaves the panel free", async () => {
  await openTab("tools");
  if (!nodes("[data-role^='mise.btn:remove.open']").length) { await key("down"); await key("enter"); }
  await until(() => nodes("[data-role^='mise.btn:remove.open']").length === 1, 10000, "details of jq");
  s.ctl("click [data-role^='mise.btn:remove.open']");
  await until(() => /Remove it from the config/.test(dialog()), 8000, "remove dialog");
  click("remove.config");
  await until(() => /unuse/.test(dialog()), 8000, "the command");
  await s.shot("dialog-remove");
  click("plan.run");
  await until(() => dialog() === "", 5000, "no dialog while it runs");
  await openTab("tasks");
  expect(body()).toMatch(/wait-one/);
  await until(() => !/jq/.test(toml()), 60000, "jq out of the config");
}, 100000);

test("no handler of the plugin failed", () => {
  expect(s.logs().split("\n").filter((l) => /handler failed|unknown icon|bundle.*error/i.test(l))).toEqual([]);
});
