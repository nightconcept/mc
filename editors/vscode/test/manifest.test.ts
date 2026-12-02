import assert from "node:assert/strict";
import * as fs from "node:fs";
import { describe, it } from "node:test";
import { CURRENT_FILE, mcTaskArgs, mcTaskLabel } from "../src/taskArgs.ts";

interface Manifest {
  contributes: {
    tomlValidation: { fileMatch: string; url: string }[];
    taskDefinitions: { type: string; properties: { command: { enum: string[] } } }[];
  };
}

const read = (rel: string): unknown => JSON.parse(fs.readFileSync(new URL(rel, import.meta.url), "utf8"));
const manifest = read("../package.json") as Manifest;
const schema = read("../schemas/mc.schema.json") as { $id: string; properties: Record<string, unknown> };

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
      "lsp",
      "package",
      "project",
      "test",
    ]);
  });
});

describe("mc task arguments", () => {
  it("maps build and test straight through", () => {
    assert.deepEqual(mcTaskArgs({ command: "build" }), ["build"]);
    assert.deepEqual(mcTaskArgs({ command: "build", args: ["--locked"] }), ["build", "--locked"]);
    assert.deepEqual(mcTaskArgs({ command: "test" }), ["test"]);
  });

  it("runs src/main.c by default and passes program args after --", () => {
    assert.deepEqual(mcTaskArgs({ command: "run" }), ["run", "src/main.c"]);
    assert.deepEqual(mcTaskArgs({ command: "run", file: "a.c", args: ["x", "y"] }), ["run", "a.c", "--", "x", "y"]);
  });

  it("labels tasks", () => {
    assert.equal(mcTaskLabel({ command: "build" }), "build");
    assert.equal(mcTaskLabel({ command: "run", file: CURRENT_FILE }), "run current file");
    assert.equal(mcTaskLabel({ command: "run", file: "a.c" }), "run a.c");
  });

  it("matches the contributed task definition", () => {
    const def = manifest.contributes.taskDefinitions.find((d) => d.type === "mc");
    assert.deepEqual(def?.properties.command.enum, ["build", "run", "test"]);
  });
});
