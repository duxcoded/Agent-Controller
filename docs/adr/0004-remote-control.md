# ADR 0004 — Remote control (chạy Claude Code từ điện thoại)

Status: accepted · 2026-11-25

## Bối cảnh

FR-03 (P0): từ điện thoại giao việc cho Claude Code trên PC, gửi tiếp prompt, dừng. Đây là lần đầu relay/điện thoại có thể làm PC **chạy** thứ gì đó, nên rủi ro cao hơn hẳn giám sát (ADR 0002) và duyệt quyền (ADR 0003). Session Claude Code đang mở trong terminal/IDE không có API điều khiển từ ngoài.

## Quyết định

1. Chỉ điều khiển **session do Pygg Sync tự chạy** ("managed"): agent chạy `claude -p <prompt> --output-format stream-json --verbose --permission-mode default` (tiếp tục bằng `--resume <session_id>`). Session terminal/IDE vẫn chỉ giám sát.
2. **Tắt mặc định, chỉ bật trên PC** (app desktop "Remote control" hoặc `pygg-sync remote on`), lưu ở `~/.pygg-sync/control.json`. Agent đọc lại file mỗi lệnh; tắt là có hiệu lực ngay.
3. **Thư mục do user thêm trên PC** (tối đa 20). Relay và điện thoại chỉ thấy/gửi id + tên; đường dẫn không bao giờ rời PC hay đến từ relay. Gỡ thư mục chặn ngay prompt tiếp theo ở đó.
4. Relay chỉ chuyển **id và nội dung prompt** (≤4.000 ký tự). Không có lệnh shell, cờ CLI, biến môi trường hay đường dẫn nào đến từ relay. Prompt được truyền làm một đối số tiến trình (không qua shell); Windows chỉ dùng `claude.exe`.
5. Claude chạy với tài khoản user, **chế độ quyền mặc định và quy tắc allow sẵn có** của user. Không dùng `--dangerously-skip-permissions`, `bypassPermissions`, `acceptEdits`. Lời xin quyền của session managed luôn lên điện thoại (không có hộp thoại trên PC); hết 5 phút không trả lời = từ chối.
6. Lệnh: một lần duy nhất theo `commandId`, hết hạn sau 2 phút nếu PC chưa nhận, chỉ từ viewer đã ghép, tối đa 10 lệnh chờ mỗi PC. Prompt bị xoá khỏi relay ngay khi giao cho PC. Activity chỉ ghi loại lệnh và kết quả.
7. Giới hạn: 4 session managed, 1 lượt chạy mỗi session, lượt ≤2 giờ, câu trả lời cuối gửi lên điện thoại ≤3.000 ký tự đã che chuỗi giống bí mật. Agent dừng → dừng mọi lượt đang chạy.

## Hệ quả

- Prompt và câu trả lời cuối đi qua relay **không E2EE**: ai kiểm soát relay đọc được, và ai cầm điện thoại đã ghép có thể chạy Claude trong các thư mục cho phép. Cảnh báo hiển thị khi bật.
- Kẻ chiếm relay không thể chạy gì trên PC chưa bật Remote control, và trên PC đã bật cũng chỉ gửi được prompt vào các thư mục user chọn; quyền tool vẫn theo quy tắc của user và phải được duyệt.
- Chưa có: chọn model/permission mode từ điện thoại, xem toàn bộ transcript, AskUserQuestion trong session headless (Claude Code không cung cấp trong `-p`), hàng đợi task (M5).

## Kiểm chứng

- `tests/remote-control.test.mjs`: bật/tắt, đích hợp lệ, trùng id, hết hạn, hàng đợi giới hạn, long-poll đánh thức, prompt không lưu sau khi giao, activity không chứa prompt/câu trả lời, không có trường đường dẫn.
- `native/agent/tests/control.rs` (với `examples/fake_claude.rs`): stream-json, cấu hình chỉ trên PC, từ chối khi tắt/thư mục lạ/hết hạn/trùng lệnh/bận, chạy–tiếp tục–dừng–lỗi, gỡ thư mục chặn prompt, câu trả lời được che.

## Addendum 2026-11-25: continuing sessions started on the PC

The phone may also send the next prompt to a Claude Code session the user started on the PC (desktop app or terminal), using `claude -p --resume <session id>` in that session's folder as a managed run. Allowed only when Remote control is on, the session is not running, and its folder is an allowed folder — or the user turned on "Continue any Claude Code session" on the PC (off by default). The session id and folder never leave the PC; the phone only sees `canContinue`. See docs/48.
