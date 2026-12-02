// Pure mapping from an `mc` task definition to the mc argv. No `vscode`
// import so it is unit-testable with node:test.

export type McTaskCommand = "build" | "run" | "test";

export const MC_TASK_COMMANDS: readonly McTaskCommand[] = ["build", "run", "test"];

export interface McTaskFields {
  command: McTaskCommand;
  file?: string | undefined;
  output?: string | undefined;
  args?: readonly string[] | undefined;
}

/** VS Code variable for the active editor's file, resolved by the task system. */
export const CURRENT_FILE = "${file}";

export function isMcTaskCommand(value: unknown): value is McTaskCommand {
  return typeof value === "string" && (MC_TASK_COMMANDS as readonly string[]).includes(value);
}

function given(value: string | undefined): value is string {
  return value !== undefined && value.trim() !== "";
}

/**
 * Arguments passed to `mc`:
 * - build: `mc build [args]` (no args = project mode, reads mc.toml)
 * - run:   `mc run [output] [-- args]` builds and runs the mc.toml project;
 *          with `file`, `mc run <file> [-- args]` runs that one file
 *          (args go to the program either way)
 * - test:  `mc test [args]`
 */
export function mcTaskArgs(def: McTaskFields): string[] {
  const extra = [...(def.args ?? [])];
  switch (def.command) {
    case "build":
      return ["build", ...extra];
    case "test":
      return ["test", ...extra];
    case "run": {
      const target = given(def.file) ? [def.file] : given(def.output) ? [def.output] : [];
      return extra.length > 0 ? ["run", ...target, "--", ...extra] : ["run", ...target];
    }
  }
}

/** Label shown in "Tasks: Run Task". */
export function mcTaskLabel(def: McTaskFields): string {
  if (def.command !== "run") return def.command;
  if (given(def.file)) return def.file === CURRENT_FILE ? "run current file" : `run ${def.file}`;
  return given(def.output) ? `run ${def.output}` : "run";
}
