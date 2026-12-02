import assert from "node:assert/strict";
import { describe, it } from "node:test";
import { CURRENT_FILE, needsExplicitCwd, planProjectTasks, projectTaskLabel } from "../src/taskArgs.ts";

describe("planProjectTasks", () => {
  it("provides build, test, run and run-current-file for a single project, unqualified", () => {
    const plan = planProjectTasks([{ root: "/ws", label: "calc", folderRoot: "/ws" }]);
    assert.deepEqual(
      plan.map((t) => t.label),
      ["build", "test", "run", "run current file"],
    );
    assert.ok(plan.every((t) => t.cwd === "/ws" && t.definition.cwd === undefined));
    assert.equal(plan[3]?.definition.file, CURRENT_FILE);
  });

  it("names tasks after their project when there are several", () => {
    const plan = planProjectTasks([
      { root: "/one", label: "app", folderRoot: "/one" },
      { root: "/two", label: "lib", folderRoot: "/two" },
    ]);
    assert.deepEqual(
      plan.map((t) => t.label),
      [
        "build (app)",
        "test (app)",
        "run (app)",
        "run current file (app)",
        "build (lib)",
        "test (lib)",
        "run (lib)",
        "run current file (lib)",
      ],
    );
    assert.deepEqual(
      plan.filter((t) => t.label.endsWith("(lib)")).map((t) => t.cwd),
      ["/two", "/two", "/two", "/two"],
    );
  });

  it("pins cwd for projects below their workspace folder root", () => {
    const plan = planProjectTasks([
      { root: "/ws", label: "outer", folderRoot: "/ws" },
      { root: "/ws/examples/inner", label: "inner", folderRoot: "/ws" },
    ]);
    const inner = plan.filter((t) => t.label.endsWith("(inner)"));
    assert.ok(inner.every((t) => t.definition.cwd === "/ws/examples/inner" && t.cwd === "/ws/examples/inner"));
    assert.ok(plan.filter((t) => t.label.endsWith("(outer)")).every((t) => t.definition.cwd === undefined));
  });

  it("compares Windows folder roots case- and separator-insensitively", () => {
    assert.equal(needsExplicitCwd({ root: "c:\\Work\\App", label: "a", folderRoot: "C:/work/app/" }), false);
    assert.equal(needsExplicitCwd({ root: "C:\\work\\app\\sub", label: "a", folderRoot: "C:\\work\\app" }), true);
    assert.equal(needsExplicitCwd({ root: "/x", label: "a" }), true);
  });
});

describe("projectTaskLabel", () => {
  it("qualifies only when given a project", () => {
    assert.equal(projectTaskLabel({ command: "test" }, undefined), "test");
    assert.equal(projectTaskLabel({ command: "run", output: "srv" }, "web"), "run srv (web)");
  });
});
