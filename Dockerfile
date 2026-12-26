# syntax=docker/dockerfile:1

# =============================================================================
# Node installs, builds and serves; pnpm owns the dependency tree.
#
# The build stage used to run Vite under Bun for speed. Bun 1.3.14 crashes in
# `vite build` on many CI runs ("panic: Segmentation fault ... a bug in Bun, not
# your code"), so the build runs on the same Node as the other stages.
# =============================================================================

# ---- Stage 1: dependency tree + Prisma client, on Node ----------------------
FROM node:22-alpine AS deps
WORKDIR /app

# Pinned rather than via corepack: this project declares `devEngines.packageManager`
# as a RANGE (`pnpm@^11.13.0`), which corepack rejects — it demands exact semver.
# 11.18.0 is the version that generated the committed lockfile.
RUN npm install -g pnpm@11.18.0

COPY package.json pnpm-lock.yaml pnpm-workspace.yaml ./
RUN pnpm install --frozen-lockfile

# prisma.config.ts resolves env('DATABASE_URL') at load time and throws if it is
# absent. `generate` never opens the database, so any well-formed value will do.
ENV DATABASE_URL="file:/tmp/generate-placeholder.db"
COPY prisma ./prisma
COPY prisma.config.ts ./
RUN pnpm exec prisma generate

# ---- Stage 2: build the app --------------------------------------------------
FROM deps AS build

# Reuses the installed tree and the generated Prisma client from stage 1.
COPY . .

ENV DATABASE_URL="file:/tmp/build-placeholder.db"
RUN pnpm exec vite build

# ---- Stage 3: prune to production deps --------------------------------------
# Pruning must happen in a stage the runtime does NOT inherit. Docker layers are
# additive: copying the full dev tree and pruning afterwards leaves both the
# ~494 MB copy and the rewrite in the final image. Here the dev tree never
# crosses the boundary — only the pruned result does.
#
# `pnpm prune --prod` alone is not enough: it rewrites the top-level symlinks
# but leaves every package physically present in the .pnpm virtual store. And a
# clean `pnpm install --prod` is no better, because @prisma/client declares a
# PEER DEPENDENCY on the `prisma` CLI — so a production install still drags in
# Studio, effect, TypeScript and pglite: ~170 MB the server never imports.
#
# So the fat is removed explicitly. Every entry below is a build- or CLI-time
# concern, or client-side only. If you add one, verify it by running the image
# and exercising /api/sites, /api/search and /api/sites/[epaId] — a wrongly
# deleted package fails at request time, not at build time.
FROM deps AS pruned
# --ignore-scripts is load-bearing: package.json defines `prepare: svelte-kit
# sync`, and pnpm 11.18.0 (pinned above) fires lifecycle hooks during prune.
# That hook would run while prune is removing @sveltejs/kit itself, failing
# with "svelte-kit: not found". This flag is defensive regardless of that
# behaviour — nothing here needs a lifecycle script, the app is already built.
RUN pnpm prune --prod --ignore-scripts \
 && rm -rf \
      node_modules/.pnpm/prisma@*                `# CLI: generate already ran` \
      node_modules/.pnpm/@prisma+studio-core@*   `# Prisma Studio, a dev GUI` \
      node_modules/.pnpm/@prisma+dev@*           `# dev-only tooling` \
      node_modules/.pnpm/effect@*                `# pulled in by the CLI` \
      node_modules/.pnpm/typescript@*            `# build-time only` \
      node_modules/.pnpm/@electric-sql+pglite@*  `# Postgres-in-WASM, unused here` \
      node_modules/.pnpm/maplibre-gl@*           `# client-side only; in the browser bundle` \
      node_modules/.pnpm/@types+*                `# types are compile-time` \
      node_modules/.pnpm/react@* \
      node_modules/.pnpm/react-dom@*             `# Studio's UI, not this app` \
      node_modules/.pnpm/@prisma+engines@*       `# schema engine: migrations only, ~21 MB` \
      `# --- Reachable only from the prisma CLI's peer dependency. @prisma/client` \
      `# declares a peer dep on the CLI, so pnpm keeps the CLI's whole transitive` \
      `# tree in the virtual store even after --prod. Every entry below was checked` \
      `# against the external imports of build/ and appears in none of them.` \
      node_modules/.pnpm/@maplibre+maplibre-gl-style-spec@* `# client-side; in the browser bundle` \
      node_modules/.pnpm/elkjs@*                 `# graph layout for Studio, ~8 MB` \
      node_modules/.pnpm/fast-check@*            `# property-testing library, ~5 MB` \
      node_modules/.pnpm/remeda@*                `# Studio utils, ~6 MB` \
      node_modules/.pnpm/lodash@*                `# Studio utils, ~5 MB` \
      node_modules/.pnpm/@visx+*                 `# Studio charts` \
      node_modules/.pnpm/ajv@*                   `# schema validation, build-time` \
      node_modules/.pnpm/jiti@*                  `# TS loader, build-time` \
      node_modules/.pnpm/csstype@*               `# types, compile-time` \
      node_modules/.pnpm/@maplibre+mlt@*         `# client-side tile decoder` \
      node_modules/.pnpm/@electric-sql+pglite-tools@* `# Postgres tooling, unused here` \
      `# better-sqlite3 ships the SQLite C amalgamation and its own C++ sources.` \
      `# The module is compiled during the deps stage, so the only artifact that` \
      `# can still be loaded is build/Release/better_sqlite3.node (~2.3 MB); deps/` \
      `# alone is ~10 MB of .c/.h that nothing reads at runtime.` \
      node_modules/.pnpm/better-sqlite3@*/node_modules/better-sqlite3/deps \
      node_modules/.pnpm/better-sqlite3@*/node_modules/better-sqlite3/src \
      node_modules/.pnpm/better-sqlite3@*/node_modules/better-sqlite3/binding.gyp \
 && find node_modules/.pnpm/@prisma+client@*/node_modules/@prisma/client/runtime \
      -name 'query_compiler_*' ! -name '*sqlite*' -delete \
 && find node_modules/.pnpm/@prisma+client@*/node_modules/@prisma/client/runtime \
      -name 'query_compiler_*sqlite*.js' -delete
# Prisma ships a WASM query compiler for every database it supports — SQL Server,
# PostgreSQL, CockroachDB and MySQL are ~4.7 MB each in both .js and .mjs. This
# app's datasource provider is sqlite, so only the sqlite compiler can ever load.
#
# The second find drops the CommonJS half of what survives. adapter-node emits an
# ESM server (build/index.js is `import`-based), so only the .mjs base64 payloads
# are reachable; the .js twins are byte-for-byte dead weight at ~8 MB.
#
# NOTE for whoever edits this list: `valibot` looks like a dev dependency and is
# not — @sveltejs/kit imports it at runtime. Removing it fails at request time,
# not build time. Verify any addition by running the image against a real
# database and exercising /, /api/sites, /api/search and /api/sites/[epaId];
# `docker build` will happily produce a broken image.

# ---- Stage 4: serve on Node -------------------------------------------------
FROM node:22-alpine AS runtime
WORKDIR /app
ENV NODE_ENV=production

# No package manager installed here: node_modules arrives prebuilt, and the
# entrypoint is plain `node`. That alone drops the ~52 MB global pnpm install.
#
# The base image still ships npm and corepack, which this image never invokes —
# nothing in it runs a package manager, and CMD is `node` directly. Removing
# them is ~18 MB and also drops the largest source of CVE noise in a scan of
# this image, since npm's own dependency tree is the bulk of what a scanner
# finds in node:alpine.
RUN rm -rf /usr/local/lib/node_modules/npm \
           /usr/local/lib/node_modules/corepack \
           /usr/local/bin/npm /usr/local/bin/npx /usr/local/bin/corepack /opt/yarn*

COPY package.json ./
COPY --from=pruned /app/node_modules ./node_modules
COPY --from=build /app/build ./build

# The database is mounted, never baked in: ~3 MB of ingested EPA data with its
# own lifecycle. `pnpm download` populates it; see README.
ENV DATABASE_URL="file:/data/dev.db"
ENV HOST=0.0.0.0
ENV PORT=3000
EXPOSE 3000
VOLUME ["/data"]

CMD ["node", "build/index.js"]
