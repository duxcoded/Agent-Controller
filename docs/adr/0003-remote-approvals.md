# ADR 0003 — Remote approvals (duyệt quyền từ điện thoại)

Status: accepted · 2026-11-25 · bổ sung cho ADR 0002 điều 5

## Bối cảnh

FR-04 (P0): khi Claude Code xin quyền chạy tool, user ở xa máy phải trả lời được từ điện thoại. Đây là hook **điều khiển** đầu tiên: nó có thể quyết định thay user và có thể làm Claude chờ. ADR 0002 yêu cầu tính năng như vậy phải opt-in và có ADR riêng.

## Quyết định

1. Chỉ dùng hook `PermissionRequest` của Claude Code (chạy đúng lúc Claude sắp hỏi quyền). Không dùng `PreToolUse`, không bao giờ dùng exit 2.
2. **Opt-in theo thời điểm, không theo cài đặt**: hook luôn được cài nhưng trả về ngay (`{}` → hộp thoại bình thường) trừ khi: user bật **Away** cho PC đó từ điện thoại, relay vừa nhận heartbeat (≤60 s), *và* không ai dùng bàn phím/chuột của PC trong 60 s (Windows `GetLastInputInfo`). Người ngồi ở PC luôn thấy hộp thoại ngay. Away tắt khi user bấm "I'm back" trên app desktop hoặc tắt trên điện thoại.
   - Không dùng "có prompt mới" làm dấu hiệu user đã về: thử thật cho thấy các session Claude khác trên cùng PC (agent, session nền) cũng gửi prompt và tắt Away sai.
3. **Chờ có giới hạn**: tối đa 300 s (entry settings.json `timeout: 330`, hook đọc ≤305 s, agent hết hạn 300 s). Hết giờ, agent/relay/mạng lỗi, hook thiếu, JSON lỗi → không có quyết định → Claude Code hiện hộp thoại trên PC. Không có đường lỗi nào dẫn tới "allow".
4. Quyết định chỉ đến từ viewer đã ghép, cho đúng approvalId (UUID v4) mà chính PC đó báo trong heartbeat, chưa hết hạn, một lần duy nhất. PC bỏ qua quyết định cho id lạ.
5. Dữ liệu rời PC: tên tool + tóm tắt ≤300 ký tự (lệnh Bash, đường dẫn file, URL, pattern) đã che chuỗi giống bí mật (`key=…`, `Bearer …`, `-p …`, `user:pass@`, chuỗi opaque ≥24 ký tự). Không gửi nội dung file, mô tả, diff. Relay giữ tóm tắt trong heartbeat mới nhất (không E2EE), không ghi vào activity, log hay push.
6. Deny trả kèm message để Claude biết user đã từ chối từ điện thoại.

## Hệ quả

- Khi Away bật, lời xin quyền xảy ra lúc PC rảnh ≥60 s sẽ chờ điện thoại; nếu user quay lại máy giữa chừng, hộp thoại PC có thể chậm tới khi trả lời trên điện thoại / hết 5 phút. Chưa kiểm chứng việc Claude Code có hiện hộp thoại song song trong lúc hook chờ.
- Agent cũ (không biết approvals) và relay cũ vẫn tương thích: field mới đều optional; relay cũ không trả `decisions` nên hook luôn rơi về hộp thoại PC.
- AskUserQuestion, Cursor, Codex chưa hỗ trợ.

## Kiểm chứng

- `native/hook/tests/approval.rs` (schema quyết định, che bí mật, giới hạn tóm tắt, không phá fixture quan sát).
- `native/agent/src/approvals.rs` (unit) và `native/agent/tests/approvals.rs` (Away tắt trả về ngay < 500 ms; Away bật chờ và trả quyết định; session đi tiếp thì trả hook về hộp thoại nhưng Away giữ nguyên; "I'm back" tắt Away).
- `tests/remote-approvals.test.mjs` (một lần duy nhất, hết hạn, sai PC, device không tự duyệt, audit không chứa tóm tắt, Away).
