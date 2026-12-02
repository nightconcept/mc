import assert from "node:assert/strict";
import * as fs from "node:fs";
import { describe, it } from "node:test";
import { CURRENT_FILE, mcTaskArgs, mcTaskLabel } from "../src/taskArgs.ts";

interface Manifest {
  contributes: {
    commands: { command: string; title: string }[];
    tomlValidation: { fileMatch: string; url: string }[];
    taskDefinitions: { type: string; properties: { command: { enum: string[] } } & Record<string, unknown> }[];
  };
}

interface SchemaSection {
  properties: Record<string, { type?: string; minimum?: number; default?: unknown }>;
}

const read = (rel: string): unknown => JSON.parse(fs.readFileSync(new URL(rel, import.meta.url), "utf8"));
const manifest = read("../package.json") as Manifest;
const schema = read("../schemas/mc.schema.json") as { $id: string; properties: Record<string, SchemaSection> };

describe("mc.toml schema", () => {
  it("is the schema contributed via tomlValidation", () => {
    const rule = manifest.contributes.tomlValidation[0];
    assert.equal(rule?.fileMatch, "mc.toml");
    assert.equal(rule?.url, schema.$id);
    assert.ok(rule?.url.endsWith("/editors/vscode/schemas/mc.schema.json"));
  });

  it("covers exactly the sections mc reads", () => {
    assert.deepEqual(Object.keys(schema.properties).sort(), [
      "build",
      "dependencies",
      "fmt",
      "lint",
      "package",
      "project",
      "test",
    ]);
  });

  it("lists the [lint] keys mc reads (src/lint/config.zig)", () => {
    assert.deepEqual(Object.keys(schema.properties["lint"]?.properties ?? {}).sort(), [
      "check_options",
      "checks",
      "exclude_header_filter_regex",
      "header_filter_regex",
      "system_headers",
      "warnings_as_errors",
    ]);
  });

  it("describes [test] timeout as whole seconds, default 10", () => {
    const timeout = schema.properties["test"]?.properties["timeout"];
    assert.equal(timeout?.type, "integer");
    assert.equal(timeout?.minimum, 0);
    assert.equal(timeout?.default, 10);
  });
});

describe("mc task arguments", () => {
  it("maps build and test straight through", () => {
    assert.deepEqual(mcTaskArgs({ command: "build" }), ["build"]);
    assert.deepEqual(mcTaskArgs({ command: "build", args: ["--locked"] }), ["build", "--locked"]);
    assert.deepEqual(mcTaskArgs({ command: "test" }), ["test"]);
  });

  it("runs the mc.toml project by default and passes program args after --", () => {
    assert.deepEqual(mcTaskArgs({ command: "run" }), ["run"]);
    assert.deepEqual(mcTaskArgs({ command: "run", args: ["x", "y"] }), ["run", "--", "x", "y"]);
    assert.deepEqual(mcTaskArgs({ command: "run", output: "server" }), ["run", "server"]);
    assert.deepEqual(mcTaskArgs({ command: "run", output: "server", args: ["-v"] }), ["run", "server", "--", "-v"]);
  });

  it("runs one file when given, ignoring output", () => {
    assert.deepEqual(mcTaskArgs({ command: "run", file: CURRENT_FILE }), ["run", CURRENT_FILE]);
    assert.deepEqual(mcTaskArgs({ command: "run", file: "a.c", args: ["x", "y"] }), ["run", "a.c", "--", "x", "y"]);
    assert.deepEqual(mcTaskArgs({ command: "run", file: "a.c", output: "server" }), ["run", "a.c"]);
    assert.deepEqual(mcTaskArgs({ command: "run", file: " ", output: "" }), ["run"]);
  });

  it("labels tasks", () => {
    assert.equal(mcTaskLabel({ command: "build" }), "build");
    assert.equal(mcTaskLabel({ command: "run" }), "run");
    assert.equal(mcTaskLabel({ command: "run", output: "server" }), "run server");
    assert.equal(mcTaskLabel({ command: "run", file: CURRENT_FILE }), "run current file");
    assert.equal(mcTaskLabel({ command: "run", file: "a.c" }), "run a.c");
  });

  it("matches the contributed task definition", () => {
    const def = manifest.contributes.taskDefinitions.find((d) => d.type === "mc");
    assert.deepEqual(def?.properties.command.enum, ["build", "run", "test"]);
    assert.ok(def && "file" in def.properties && "output" in def.properties);
  });

  it("contributes project and current-file run commands", () => {
    const titles = Object.fromEntries(manifest.contributes.commands.map((c) => [c.command, c.title]));
    assert.equal(titles["mc.run"], "Run");
    assert.equal(titles["mc.runFile"], "Run Current File");
  });

  it("contributes the status bar's command picker and output commands", () => {
    const titles = Object.fromEntries(manifest.contributes.commands.map((c) => [c.command, c.title]));
    assert.equal(titles["mc.showCommands"], "Show Commands");
    assert.equal(titles["mc.showOutput"], "Show Output");
  });
});
