// Bundles src/extension.ts (and vscode-languageclient) into dist/extension.js.
// dist/meta.json lists the bundle's inputs; scripts/notices.mjs reads it to
// build THIRD_PARTY_NOTICES.txt.
import { mkdirSync, writeFileSync } from "node:fs";
import * as esbuild from "esbuild";

const production = process.argv.includes("--production");
const watch = process.argv.includes("--watch");

const ctx = await esbuild.context({
  entryPoints: ["src/extension.ts"],
  bundle: true,
  format: "cjs",
  platform: "node",
  target: "node20",
  outfile: "dist/extension.js",
  external: ["vscode"],
  minify: production,
  sourcemap: !production,
  sourcesContent: false,
  logLevel: "info",
  metafile: true,
  plugins: [
    {
      name: "metafile",
      setup(build) {
        build.onEnd((result) => {
          if (result.metafile) {
            mkdirSync("dist", { recursive: true });
            writeFileSync("dist/meta.json", JSON.stringify(result.metafile, null, 2) + "\n");
          }
        });
      },
    },
  ],
});

if (watch) {
  await ctx.watch();
} else {
  await ctx.rebuild();
  await ctx.dispose();
}
