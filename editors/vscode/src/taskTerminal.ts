// Pseudoterminal that runs one non-interactive mc command (build, test) and
// streams its output with diagnostic paths made absolute against the
// project root, so `$mc` / `$mc-test` resolve them correctly even when the
// project is not its workspace folder's root.

import { type ChildProcess, spawn } from "node:child_process";
import * as vscode from "vscode";
import { ProblemPathRewriter } from "./problemMatcher.ts";

export class McTaskTerminal implements vscode.Pseudoterminal {
  private readonly writeEmitter = new vscode.EventEmitter<string>();
  private readonly closeEmitter = new vscode.EventEmitter<number>();
  private child: ChildProcess | undefined;
  private done = false;
  private readonly command: string;
  private readonly args: readonly string[];
  private readonly cwd: string;

  readonly onDidWrite = this.writeEmitter.event;
  readonly onDidClose = this.closeEmitter.event;

  constructor(command: string, args: readonly string[], cwd: string) {
    this.command = command;
    this.args = args;
    this.cwd = cwd;
  }

  open(): void {
    this.writeEmitter.fire(`\x1b[2m> mc ${this.args.join(" ")}  (${this.cwd})\x1b[0m\r\n`);
    const out = new ProblemPathRewriter(this.cwd);
    const err = new ProblemPathRewriter(this.cwd);
    let child: ChildProcess;
    try {
      child = spawn(this.command, [...this.args], { cwd: this.cwd, env: process.env, windowsHide: true });
    } catch (e) {
      this.finish(`mc: failed to start ${this.command}: ${e instanceof Error ? e.message : String(e)}`, 1);
      return;
    }
    this.child = child;
    child.stdout?.setEncoding("utf8");
    child.stderr?.setEncoding("utf8");
    child.stdout?.on("data", (chunk: string) => this.write(out.push(chunk)));
    child.stderr?.on("data", (chunk: string) => this.write(err.push(chunk)));
    child.on("error", (e) => this.finish(`mc: failed to start ${this.command}: ${e.message}`, 1));
    child.on("close", (code, signal) => {
      this.write(out.end() + err.end());
      this.finish(signal ? `mc: terminated by ${signal}` : undefined, code ?? 1);
    });
  }

  close(): void {
    this.kill();
  }

  handleInput(data: string): void {
    if (data === "\x03") this.kill();
  }

  private kill(): void {
    if (this.child && this.child.exitCode === null && !this.child.killed) this.child.kill();
  }

  private write(text: string): void {
    if (text !== "" && !this.done) this.writeEmitter.fire(text);
  }

  private finish(message: string | undefined, code: number): void {
    if (this.done) return;
    if (message) this.write(`${message}\r\n`);
    this.done = true;
    this.closeEmitter.fire(code);
  }
}
