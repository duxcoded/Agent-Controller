# CLI và npm (`@pygg-sync/cli`)

Dùng Pygg Sync không cần cài Desktop app:

```
npx @pygg-sync/cli@dev install        # hoặc npm i -g @pygg-sync/cli@dev && pygg-sync install
pygg-sync connect <code>
pygg-sync status | start | stop | disconnect | doctor
pygg-sync uninstall [--forget]
```

`--json` cho đầu ra máy đọc. Binary Rust `native/cli` (`pygg-sync`) gọi cùng `installer` với app.

- `install`: copy `pygg-sync-agent` + `pygg-sync-hook` từ gói npm sang `~/.pygg-sync/bin` (để hook không trỏ vào `node_modules`), cài hook, đăng ký `HKCU\…\Run\PyggSyncAgent` = agent `--background`, khởi động agent tách khỏi terminal. Agent đang chạy thì dừng trước khi cập nhật binary.
- `stop`: chỉ dừng agent do CLI khởi động (PID file + kiểm tra tên tiến trình).
- Agent chạy từ đâu (app, CLI, lúc đăng nhập) thì khóa `agent-instance.sqlite` vẫn đảm bảo chỉ một agent ghi.

## Đóng gói

Mô hình launcher như esbuild/Biome: `@pygg-sync/cli` (JS, `packages/npm/cli`) + `@pygg-sync/win32-x64` (optional dependency theo `os`/`cpu`, chứa 3 binary). `npm run native:build` rồi `node scripts/npm-pack.mjs` → `dist/npm/*.tgz`. Hướng dẫn phát hành: `packages/npm/PUBLISHING.md`. Chưa publish; cần tạo org `pygg-sync` trên npm.

## Giới hạn

Chỉ Windows x64 (vault và startup qua CLI chỉ có trên Windows). macOS LaunchAgent / Linux systemd user và gói nền tảng tương ứng là việc sau. Binary chưa ký.
