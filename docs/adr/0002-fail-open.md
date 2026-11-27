# ADR 0002 — Fail-open monitoring

Status: accepted · 2026-11-25

## Bối cảnh

Lần cài Desktop đầu tiên trên Windows ghi hook Claude Code dạng PowerShell (`& '\\?\C:\…\pygg-sync-hook.exe' …`). Claude Code chạy hook bằng Git Bash, bash báo lỗi cú pháp và thoát mã 2 — với Claude Code mã 2 nghĩa là **chặn prompt**. Mọi prompt của user bị chặn cho tới khi xóa hook bằng tay.

## Quyết định

Pygg Sync là công cụ giám sát. Hook giám sát **không bao giờ được làm AI agent dừng hoặc chậm đáng kể**, dù Pygg Sync crash, mất kết nối, bị gỡ cài đặt hay chính lệnh hook sai.

1. Binary `pygg-sync-hook` luôn thoát 0, nuốt mọi lỗi (thiếu token, collector chết, JSON hỏng), I/O giới hạn 350 ms/thao tác, đầu ra trung tính (`{}`).
2. Lệnh shell bọc binary luôn fail-open: POSIX `'…/pygg-sync-hook' <provider> <host> || true`; PowerShell `& '…' …; exit 0`. Binary bị xóa/không chạy được vẫn ra mã 0.
3. Shell đúng với provider: Claude Code luôn POSIX (bash, kể cả Windows); đường dẫn không có tiền tố `\\?\`, Windows dùng `C:/…` trong bash.
4. Timeout trong config provider (3 s) là lớp bảo vệ cuối khi binary treo. Status line Claude (quota, docs/46) cũng fail-open: lệnh bọc chạy lệnh cũ của user dù hook thiếu hay lỗi.
5. Hook chỉ quan sát. Ngoại lệ duy nhất: `PermissionRequest` cho remote approvals, opt-in qua Away, chờ có giới hạn và mọi lỗi rơi về hộp thoại PC — xem ADR 0003.
6. Cài/gỡ chỉ thêm/xóa entry của Pygg Sync (lệnh chứa `pygg-sync-hook`), giữ nguyên mọi cấu hình khác của user.

## Kiểm chứng

- `native/agent/tests/setup.rs::missing_hook_binary_does_not_block_in_bash`: chạy thật lệnh sinh ra trong bash với exe không tồn tại → mã 0.
- `native/agent/tests/installer.rs`: thay hook lỗi cũ, giữ hook của user, chịu được việc Claude Code tự ghi lại file đổi thứ tự key.
- Mỗi provider mới phải có test tương tự trước khi bật cài tự động.
