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

/** A project as the task provider sees it. */
export interface TaskProject {
  /** Directory containing mc.toml (the task's cwd). */
  root: string;
  /** Unique display name. */
  label: string;
  /** Root of the workspace folder holding the project, if any. */
  folderRoot?: string | undefined;
}

export interface PlannedTask {
  /** Task definition; `cwd` is set when the project isn't its folder's root. */
  definition: McTaskFields & { cwd?: string };
  /** Name shown in "Tasks: Run Task". */
  label: string;
  /** Directory mc runs in. */
  cwd: string;
}

const PROVIDED: readonly McTaskFields[] = [
  { command: "build" },
  { command: "test" },
  { command: "run" },
  { command: "run", file: CURRENT_FILE },
];

function samePath(a: string, b: string): boolean {
  const norm = (s: string): string => s.replace(/[\\/]+$/, "").replace(/\\/g, "/");
  // Windows paths compare case-insensitively.
  return /^[a-z]:/i.test(a) ? norm(a).toLowerCase() === norm(b).toLowerCase() : norm(a) === norm(b);
}

/** True when a project task must pin `cwd`: the project isn't its workspace folder's root. */
export function needsExplicitCwd(project: TaskProject): boolean {
  return project.folderRoot === undefined || !samePath(project.folderRoot, project.root);
}

/** Label for a task of `project`, qualified by the project when there are several. */
export function projectTaskLabel(def: McTaskFields, projectLabel: string | undefined): string {
  const base = mcTaskLabel(def);
  return projectLabel === undefined ? base : `${base} (${projectLabel})`;
}

/**
 * The build/test/run/run-current-file tasks provided for each project. Task
 * names carry the project name when there are several projects; tasks for a
 * project below its workspace folder's root pin `cwd` in the definition so
 * VS Code can tell same-named tasks in one folder apart.
 */
export function planProjectTasks(projects: readonly TaskProject[]): PlannedTask[] {
  const many = projects.length > 1;
  const out: PlannedTask[] = [];
  for (const project of projects) {
    const pin = needsExplicitCwd(project);
    for (const fields of PROVIDED) {
      const definition: McTaskFields & { cwd?: string } = { ...fields };
      if (pin) definition.cwd = project.root;
      out.push({ definition, label: projectTaskLabel(fields, many ? project.label : undefined), cwd: project.root });
    }
  }
  return out;
}
