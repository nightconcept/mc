// One `mc lsp` language client per mc project. A client starts lazily the
// first time a C file or header inside its project opens, runs with the
// project root as its cwd (mc lsp finds mc.toml from there), and stops when
// the project's mc.toml disappears. With nested projects the innermost
// mc.toml owns a document; outer clients ignore it.

import * as vscode from "vscode";
import {
  LanguageClient,
  type LanguageClientOptions,
  type Middleware,
  type ServerOptions,
  TransportKind,
} from "vscode-languageclient/node";
import { type McProject, type ProjectRegistry, resolveMc } from "./project.ts";

/** Middleware hooks whose first argument is the document (or an event / uri for it). */
const DOCUMENT_MIDDLEWARE = [
  "didOpen",
  "didChange",
  "willSave",
  "willSaveWaitUntil",
  "didSave",
  "didClose",
  "handleDiagnostics",
  "provideDiagnostics",
  "provideCompletionItem",
  "provideHover",
  "provideSignatureHelp",
  "provideDefinition",
  "provideReferences",
  "provideDocumentHighlights",
  "provideDocumentSymbols",
  "provideCodeActions",
  "provideCodeLenses",
  "provideDocumentFormattingEdits",
  "provideDocumentRangeFormattingEdits",
  "provideDocumentRangesFormattingEdits",
  "provideOnTypeFormattingEdits",
  "provideRenameEdits",
  "prepareRename",
  "provideDocumentLinks",
  "provideTypeDefinition",
  "provideImplementation",
  "provideDocumentColors",
  "provideDeclaration",
  "provideFoldingRanges",
  "provideSelectionRanges",
  "prepareCallHierarchy",
  "provideDocumentSemanticTokens",
  "provideDocumentSemanticTokensEdits",
  "provideDocumentRangeSemanticTokens",
  "provideLinkedEditingRange",
  "prepareTypeHierarchy",
  "provideInlineValues",
  "provideInlayHints",
  "provideInlineCompletionItems",
] as const;

function uriOf(arg: unknown): vscode.Uri | undefined {
  if (arg instanceof vscode.Uri) return arg;
  if (typeof arg !== "object" || arg === null) return undefined;
  const o = arg as { uri?: unknown; document?: { uri?: unknown } };
  if (o.uri instanceof vscode.Uri) return o.uri;
  if (o.document?.uri instanceof vscode.Uri) return o.document.uri;
  return undefined;
}

/** Middleware that drops every document request/notification `owns` rejects. */
function ownedDocumentsOnly(owns: (uri: vscode.Uri) => boolean): Middleware {
  const middleware: Record<string, unknown> = {};
  for (const name of DOCUMENT_MIDDLEWARE) {
    middleware[name] = (...args: unknown[]) => {
      const next = args[args.length - 1] as (...a: unknown[]) => unknown;
      const uri = uriOf(args[0]);
      if (uri && !owns(uri)) {
        if (name === "handleDiagnostics") return undefined;
        // Notifications resolve to nothing, providers to "no result";
        // willSaveWaitUntil must hand VS Code a thenable of edits.
        return Promise.resolve(name === "willSaveWaitUntil" ? [] : undefined);
      }
      return next(...args.slice(0, -1));
    };
  }
  return middleware as Middleware;
}

/** True for documents mc lsp serves: C sources, and `*.h` that VS Code labels C++. */
export function isMcDocument(doc: vscode.TextDocument): boolean {
  if (doc.uri.scheme !== "file") return false;
  return doc.languageId === "c" || (doc.languageId === "cpp" && doc.uri.fsPath.toLowerCase().endsWith(".h"));
}

export interface ClientManagerOptions {
  output: vscode.LogOutputChannel;
  /** Called when mc cannot be found (once per start attempt). */
  onNotFound: () => void;
  /** Called after the first client of this session is running. */
  onFirstStart: () => void;
}

export class ClientManager implements vscode.Disposable {
  private readonly clients = new Map<string, LanguageClient>();
  private readonly starting = new Map<string, Promise<void>>();
  private readonly disposables: vscode.Disposable[] = [];
  private notifiedFirst = false;
  private readonly registry: ProjectRegistry;
  private readonly opts: ClientManagerOptions;

  constructor(registry: ProjectRegistry, opts: ClientManagerOptions) {
    this.registry = registry;
    this.opts = opts;
    this.disposables.push(
      vscode.workspace.onDidOpenTextDocument((doc) => void this.ensureFor(doc)),
      registry.onDidChange(() => void this.reconcile()),
    );
  }

  dispose(): void {
    for (const d of this.disposables) d.dispose();
  }

  /** Roots of the running clients. */
  running(): string[] {
    return [...this.clients.keys()];
  }

  private enabled(): boolean {
    return vscode.workspace.getConfiguration("mc").get<boolean>("lsp.enabled", true);
  }

  /** Start clients for every open mc document (activation, restarts, new projects). */
  async ensureForOpenDocuments(): Promise<void> {
    await Promise.all(vscode.workspace.textDocuments.map((doc) => this.ensureFor(doc)));
  }

  /** Start the client for the project owning `doc`, if it isn't running yet. */
  async ensureFor(doc: vscode.TextDocument): Promise<void> {
    if (!this.enabled() || !isMcDocument(doc)) return;
    const project = await this.registry.ownerOfAsync(doc.uri);
    if (project) await this.start(project);
  }

  private start(project: McProject): Promise<void> {
    if (this.clients.has(project.root)) return Promise.resolve();
    let pending = this.starting.get(project.root);
    if (!pending) {
      pending = this.doStart(project).finally(() => this.starting.delete(project.root));
      this.starting.set(project.root, pending);
    }
    return pending;
  }

  private async doStart(project: McProject): Promise<void> {
    const { output } = this.opts;
    const mc = resolveMc(project.root);
    if (!mc) {
      this.opts.onNotFound();
      return;
    }

    const args = ["lsp", ...vscode.workspace.getConfiguration("mc").get<string[]>("lsp.args", [])];
    const serverOptions: ServerOptions = {
      command: mc,
      args,
      transport: TransportKind.stdio,
      options: { cwd: project.root },
    };
    const baseUri = vscode.Uri.file(project.root).toString();
    const clientOptions: LanguageClientOptions = {
      documentSelector: [
        { scheme: "file", language: "c", pattern: { baseUri, pattern: "**/*" } },
        // VS Code maps *.h to C++ by default; headers in an mc project are C.
        { scheme: "file", language: "cpp", pattern: { baseUri, pattern: "**/*.h" } },
      ],
      middleware: ownedDocumentsOnly((uri) => this.registry.ownerOf(uri)?.root === project.root),
      // One collection (marker owner) per server: the default, the client id
      // "mc", would be shared by every client, so stopping one would clear
      // the others' diagnostics, and it would also collide with the `$mc`
      // problem matcher's owner, so a build's problems and live diagnostics
      // would overwrite each other.
      diagnosticCollectionName: `mc lsp ${project.root}`,
      outputChannel: output,
      workspaceFolder: project.folder,
    };

    output.appendLine(`Starting ${mc} ${args.join(" ")} for ${project.label} (cwd: ${project.root})`);
    // Every client keeps the id "mc" so the `mc.trace.server` setting applies to all.
    const client = new LanguageClient("mc", `mc (${project.label})`, serverOptions, clientOptions);
    this.clients.set(project.root, client);
    try {
      await client.start();
    } catch (err) {
      if (this.clients.get(project.root) === client) this.clients.delete(project.root);
      const msg = err instanceof Error ? err.message : String(err);
      output.appendLine(`mc lsp failed to start for ${project.label}: ${msg}`);
      void vscode.window
        .showErrorMessage(`mc: language server for ${project.label} failed to start: ${msg}`, "Show Output")
        .then((pick) => {
          if (pick) output.show();
        });
      return;
    }
    if (!this.notifiedFirst) {
      this.notifiedFirst = true;
      this.opts.onFirstStart();
    }
  }

  /** Stop the client for `root`, if any. */
  async stop(root: string): Promise<void> {
    await this.starting.get(root);
    const client = this.clients.get(root);
    if (!client) return;
    this.clients.delete(root);
    this.opts.output.appendLine(`Stopping mc lsp for ${root}`);
    try {
      await client.stop();
    } catch (err) {
      this.opts.output.appendLine(`mc lsp stop failed: ${err instanceof Error ? err.message : String(err)}`);
    }
  }

  async stopAll(): Promise<void> {
    await Promise.all([...this.starting.keys(), ...this.clients.keys()].map((root) => this.stop(root)));
  }

  /** Restart the given roots (all running clients by default), then pick up open documents. */
  async restart(roots?: readonly string[]): Promise<void> {
    if (roots) await Promise.all(roots.map((r) => this.stop(r)));
    else await this.stopAll();
    await this.ensureForOpenDocuments();
  }

  /** Stop clients whose project vanished; start clients for newly owned open documents. */
  private async reconcile(): Promise<void> {
    const live = new Set((await this.registry.all()).map((p) => p.root));
    await Promise.all(this.running().filter((root) => !live.has(root)).map((root) => this.stop(root)));
    await this.ensureForOpenDocuments();
  }
}
