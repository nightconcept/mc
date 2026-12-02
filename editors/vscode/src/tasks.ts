// TaskProvider for `"type": "mc"` tasks (mc build / mc run / mc test).

import * as fs from "node:fs";
import * as path from "node:path";
import * as vscode from "vscode";
import { configuredMcPath, findMcRoots, resolveMc } from "./project.ts";
import {
  CURRENT_FILE,
  DEFAULT_RUN_FILE,
  isMcTaskCommand,
  mcTaskArgs,
  mcTaskLabel,
  type McTaskCommand,
} from "./taskArgs.ts";

export const MC_TASK_TYPE = "mc";

export interface McTaskDefinition extends vscode.TaskDefinition {
  command: McTaskCommand;
  file?: string;
  args?: string[];
  cwd?: string;
}

function scopeFor(dir: string): vscode.WorkspaceFolder | vscode.TaskScope.Workspace {
  return vscode.workspace.getWorkspaceFolder(vscode.Uri.file(dir)) ?? vscode.TaskScope.Workspace;
}

/** Build a runnable task for `def`, executed in `root` unless `def.cwd` is set. */
export function createMcTask(
  def: McTaskDefinition,
  root: string | undefined,
  scope?: vscode.WorkspaceFolder | vscode.TaskScope,
): vscode.Task {
  const cwd = def.cwd ?? root;
  const command = resolveMc(cwd) ?? configuredMcPath();
  const execution = new vscode.ProcessExecution(command, mcTaskArgs(def), cwd ? { cwd } : {});
  const task = new vscode.Task(
    def,
    scope ?? (cwd ? scopeFor(cwd) : vscode.TaskScope.Workspace),
    mcTaskLabel(def),
    MC_TASK_TYPE,
    execution,
    def.command === "test" ? ["$mc", "$mc-test"] : ["$mc"],
  );
  if (def.command === "build") task.group = vscode.TaskGroup.Build;
  if (def.command === "test") task.group = vscode.TaskGroup.Test;
  task.presentationOptions = { reveal: vscode.TaskRevealKind.Always, clear: true };
  return task;
}

export class McTaskProvider implements vscode.TaskProvider {
  async provideTasks(): Promise<vscode.Task[]> {
    const tasks: vscode.Task[] = [];
    for (const root of await findMcRoots()) {
      const defs: McTaskDefinition[] = [
        { type: MC_TASK_TYPE, command: "build" },
        { type: MC_TASK_TYPE, command: "test" },
        { type: MC_TASK_TYPE, command: "run", file: CURRENT_FILE },
      ];
      if (fs.existsSync(path.join(root, DEFAULT_RUN_FILE))) {
        defs.push({ type: MC_TASK_TYPE, command: "run" });
      }
      for (const def of defs) {
        if (root !== scopeRoot(root)) def.cwd = root;
        tasks.push(createMcTask(def, root));
      }
    }
    return tasks;
  }

  async resolveTask(task: vscode.Task): Promise<vscode.Task | undefined> {
    const def = task.definition as Partial<McTaskDefinition>;
    if (!isMcTaskCommand(def.command)) return undefined;
    const folder = typeof task.scope === "object" ? task.scope.uri.fsPath : undefined;
    const root = def.cwd ?? folder ?? (await findMcRoots())[0];
    return createMcTask(task.definition as McTaskDefinition, root, task.scope);
  }
}

/** Workspace folder path owning `dir` (used to decide whether cwd must be explicit). */
function scopeRoot(dir: string): string | undefined {
  return vscode.workspace.getWorkspaceFolder(vscode.Uri.file(dir))?.uri.fsPath;
}
