# Cài đặt một chạm (Desktop app và CLI)

User chỉ bấm **Install** trong app (hoặc `pygg-sync install`). Mọi bước khác tự động. Nguyên tắc bắt buộc: [ADR 0002 fail-open](adr/0002-fail-open.md).

## Install làm gì

1. Phát hiện Claude Code (`~/.claude`, `claude` trên PATH, extension) và Cursor (`~/.cursor`, app đã cài).
2. Với mỗi agent phát hiện được: thêm hook vào `~/.claude/settings.json` / `~/.cursor/hooks.json` (tạo `{}` nếu thư mục có mà file chưa có). Gỡ entry Pygg Sync cũ (kể cả bản lỗi) rồi thêm bản hiện tại → chạy lại bao nhiêu lần cũng vậy. Lỗi ở một agent không chặn agent khác.
3. Tạo collector secret trong Windows Credential Manager (không cần relay).
4. Bật chạy khi đăng nhập Windows và khởi động agent nền.

Codex, Copilot, Windsurf, Antigravity: chưa cài tự động (định dạng config chưa kiểm chứng) → Advanced › Manual hooks.

## Quyền sở hữu theo ngữ nghĩa

Provider tự ghi lại file cấu hình (Claude Code đổi thứ tự key), nên không dùng so khớp byte. Entry nào có lệnh chạy `pygg-sync-hook` là của Pygg Sync. Trạng thái: `installed` (khớp đúng plan hiện tại), `outdated` (có entry của mình nhưng khác), `not_installed`. Uninstall chỉ xóa entry của mình, giữ mọi chỉnh sửa khác, rồi xóa các bản backup `.pygg-sync*.bak` (chúng chứa bản sao cấu hình user). Một bản backup `.pygg-sync.bak` được ghi trước lần sửa đầu tiên. Byte-exact install/restore cũ (docs/34) vẫn còn trong thư viện nhưng app không dùng nữa; nếu bước thay file thất bại, record và backup giờ được dọn để không kẹt lần sau.

## Agent không cần relay

Agent chạy local-only khi chưa có kết nối; đọc lại vault mỗi 30 giây nên Connect/Disconnect có hiệu lực không cần khởi động lại. Biến môi trường `PYGG_SYNC_*` (phát triển) vẫn được ưu tiên. `--background` = `--collector`.

## Kết nối điện thoại

Dán mã một lần `pygg-sync:1:<base64url JSON>` (JSON `{"version":1,"kind":"device","origin":"https://…","code":"<64 hex>"}`; QR dùng cùng JSON). App/CLI gọi `POST /v1/devices/claim {code, deviceId}`, nhận token device-write và lưu vào vault. Relay: `npm run pairing:admin -- device https://relay` ([docs/39](39-device-pairing.md)).

## Mã nguồn

`native/agent/src/installer.rs` (dùng chung), `managed_hooks.rs` (`ensure_installed`, `ensure_removed`, `semantic_state`), `connect.rs`, `relay.rs` (`resolve`, `collector_secret`); app: `apps/desktop-ui/src-tauri/src/flow.rs`, giao diện `apps/desktop-ui/src`.

## Chưa kiểm chứng

Cài thật trên máy Windows sạch với Claude Code và Cursor; Cursor chạy hook bằng shell nào trên Windows (đang giả định PowerShell); máy không có Git Bash; end-to-end với relay thật; macOS/Linux (vault chỉ Windows).
