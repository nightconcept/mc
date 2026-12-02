// TaskProvider for `"type": "mc"` tasks (mc build / mc run / mc test), one
// set per mc project.

import * as path from "node:path";
import * as vscode from "vscode";
import { configuredMcPath, type McProject, type ProjectRegistry, resolveMc } from "./project.ts";
import {
  isMcTaskCommand,
  mcTaskArgs,
  mcTaskLabel,
  type McTaskCommand,
  needsExplicitCwd,
  planProjectTasks,
  projectTaskLabel,
  type TaskProject,
} from "./taskArgs.ts";
import { McTaskTerminal } from "./taskTerminal.ts";

export const MC_TASK_TYPE = "mc";

export interface McTaskDefinition extends vscode.TaskDefinition {
  command: McTaskCommand;
  file?: string;
  output?: string;
  args?: string[];
  cwd?: string;
}

function scopeFor(dir: string): vscode.WorkspaceFolder | vscode.TaskScope.Workspace {
  return vscode.workspace.getWorkspaceFolder(vscode.Uri.file(dir)) ?? vscode.TaskScope.Workspace;
}

/**
 * `run` keeps a real terminal (the program may read input), so it runs as a
 * process; mc prints absolute paths for project-mode builds there. `build`
 * and `test` run through McTaskTerminal, which makes relative diagnostic
 * paths absolute against the cwd so problem matchers find the files.
 */
function executionFor(
  def: McTaskDefinition,
  command: string,
  root: string | undefined,
  scope: vscode.WorkspaceFolder | vscode.TaskScope,
): vscode.ProcessExecution | vscode.CustomExecution {
  const cwd = def.cwd ?? root;
  if (def.command === "run" || !root) {
    return new vscode.ProcessExecution(command, mcTaskArgs(def), cwd ? { cwd } : {});
  }
  const base = typeof scope === "object" ? scope.uri.fsPath : root;
  return new vscode.CustomExecution(async (resolved) => {
    // `resolved` has ${...} variables substituted (args, cwd).
    const r = resolved as McTaskDefinition;
    const dir = r.cwd ? path.resolve(base, r.cwd) : root;
    return new McTaskTerminal(command, mcTaskArgs(r), dir);
  });
}

function asTaskProject(p: McProject): TaskProject {
  return { root: p.root, label: p.label, folderRoot: p.folder?.uri.fsPath };
}

/**
 * Build a runnable task for `def`, executed in `root` (absolute) unless
 * `def.cwd` is set.
 */
export function createMcTask(
  def: McTaskDefinition,
  root: string | undefined,
  options: { label?: string; scope?: vscode.WorkspaceFolder | vscode.TaskScope } = {},
): vscode.Task {
  const command = resolveMc(root) ?? configuredMcPath();
  const scope = options.scope ?? (root ? scopeFor(root) : vscode.TaskScope.Workspace);
  const task = new vscode.Task(
    def,
    scope,
    options.label ?? mcTaskLabel(def),
    MC_TASK_TYPE,
    executionFor(def, command, root, scope),
    def.command === "test" ? ["$mc", "$mc-test"] : ["$mc"],
  );
  if (def.command === "build") task.group = vscode.TaskGroup.Build;
  if (def.command === "test") task.group = vscode.TaskGroup.Test;
  task.presentationOptions = { reveal: vscode.TaskRevealKind.Always, clear: true };
  return task;
}

/** Task for `def` run in `project`, named like the provided one. */
export function createProjectTask(
  def: McTaskDefinition,
  project: McProject,
  all: readonly McProject[],
): vscode.Task {
  const withCwd: McTaskDefinition = needsExplicitCwd(asTaskProject(project)) ? { ...def, cwd: project.root } : def;
  const label = projectTaskLabel(def, all.length > 1 ? project.label : undefined);
  return createMcTask(withCwd, project.root, { label });
}

export class McTaskProvider implements vscode.TaskProvider {
  private readonly registry: ProjectRegistry;

  constructor(registry: ProjectRegistry) {
    this.registry = registry;
  }

  async provideTasks(): Promise<vscode.Task[]> {
    const projects = await this.registry.all();
    return planProjectTasks(projects.map(asTaskProject)).map((t) =>
      createMcTask({ type: MC_TASK_TYPE, ...t.definition } as McTaskDefinition, t.cwd, { label: t.label }),
    );
  }

  async resolveTask(task: vscode.Task): Promise<vscode.Task | undefined> {
    const def = task.definition as Partial<McTaskDefinition>;
    if (!isMcTaskCommand(def.command)) return undefined;
    const folder = typeof task.scope === "object" ? task.scope.uri.fsPath : undefined;
    // An explicit cwd wins (variables in it are resolved when the task runs).
    let root = def.cwd && !def.cwd.includes("${") ? path.resolve(folder ?? "", def.cwd) : undefined;
    if (!root) {
      // The project at the folder root, else the shallowest one inside the folder.
      const projects = await this.registry.all();
      const inFolder = folder ? projects.filter((p) => p.folder?.uri.fsPath === folder) : projects;
      root = (inFolder.find((p) => p.root === folder) ?? inFolder[0])?.root ?? folder;
    }
    return createMcTask(task.definition as McTaskDefinition, root, { scope: task.scope ?? vscode.TaskScope.Workspace });
  }
}
