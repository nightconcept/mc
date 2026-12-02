// Pure mapping from an `mc` task definition to the mc argv. No `vscode`
// import so it is unit-testable with node:test.

export type McTaskCommand = "build" | "run" | "test";

export const MC_TASK_COMMANDS: readonly McTaskCommand[] = ["build", "run", "test"];

export interface McTaskFields {
  command: McTaskCommand;
  file?: string | undefined;
  args?: readonly string[] | undefined;
}

/** Default source for `mc run` when no file is given (what `mc init` scaffolds). */
export const DEFAULT_RUN_FILE = "src/main.c";

/** VS Code variable for the active editor's file, resolved by the task system. */
export const CURRENT_FILE = "${file}";

export function isMcTaskCommand(value: unknown): value is McTaskCommand {
  return typeof value === "string" && (MC_TASK_COMMANDS as readonly string[]).includes(value);
}

/**
 * Arguments passed to `mc`:
 * - build: `mc build [args]` (no args = project mode, reads mc.toml)
 * - run:   `mc run <file> [-- args]` (args go to the program)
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
      const file = def.file && def.file.trim() !== "" ? def.file : DEFAULT_RUN_FILE;
      return extra.length > 0 ? ["run", file, "--", ...extra] : ["run", file];
    }
  }
}

/** Label shown in "Tasks: Run Task". */
export function mcTaskLabel(def: McTaskFields): string {
  if (def.command !== "run" || !def.file) return def.command;
  return def.file === CURRENT_FILE ? "run current file" : `run ${def.file}`;
}
