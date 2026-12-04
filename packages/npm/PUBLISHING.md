# Publishing `@pygg-sync/cli`

Status: published (0.1.0-dev.0 on 2026-11-25; releases from 1.2.0 on). Unsigned, Windows x64 only.

## Once

1. npm account with two-factor authentication; `npm login`.
2. Create the organization `pygg-sync` (owns the `@pygg-sync` scope): https://www.npmjs.com/org/create

## Each release

1. Raise `version` in `packages/npm/cli/package.json` and its `optionalDependencies` together (the pack script refuses a mismatch).
2. Build on Windows: `npm run native:build` (release `pygg-sync`, `pygg-sync-agent`, `pygg-sync-hook`, plus the remote desktop `pygg-sync-desk` and `pygg-sync-desk-svc`, whose SHA-256 the agent and CLI are built with).
3. `node scripts/npm-pack.mjs` → `dist/npm/pygg-sync-win32-x64-<v>.tgz` and `dist/npm/pygg-sync-cli-<v>.tgz`.
4. Check from a clean folder: `npm install <both .tgz>`, then `npx pygg-sync --launcher-info` and `npx pygg-sync status`.
5. Publish, platform package first (a release goes to `latest`; use `--tag dev` for a trial build):

```
npm publish pygg-sync-win32-x64-<v>.tgz --access public
npm publish pygg-sync-cli-<v>.tgz --access public
```
