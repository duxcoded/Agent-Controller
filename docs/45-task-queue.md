# Task queue (M5) — xếp nhiều prompt chạy lần lượt

Mở rộng Remote control ([docs/44](44-remote-control.md), [ADR 0004](adr/0004-remote-control.md)): cùng các thư mục cho phép, cùng điều kiện bật trên PC.

## Hành vi

- Mỗi thư mục có một hàng đợi; task chạy **lần lượt trong một session Claude Code nối tiếp** (`--resume`), nên task sau biết task trước đã làm gì.
- Tối đa 20 task chờ mỗi thư mục; huỷ (chỉ task đang chờ), đổi thứ tự, tạm dừng/tiếp tục từ điện thoại.
- Task **lỗi** hoặc **bị dừng** → hàng đợi tạm dừng (`reason: failed|interrupted`), bấm Resume để chạy tiếp.
- **Rate limit** (thông báo giới hạn trong kết quả hoặc `system/api_retry error=rate_limit`) → task quay lại đầu hàng, hàng đợi tạm dừng `rate_limited` tới giờ reset: lấy từ thông báo của Claude (`…|<epoch>`), nếu không có thì từ quota Claude (cửa sổ đã đầy, hoặc cửa sổ 5 giờ); không biết giờ reset → chờ user.
- **Agent khởi động lại** giữa lúc task chạy → task `interrupted`, hàng đợi tạm dừng `agent_restarted`; không bao giờ tự chạy lại (tránh làm hai lần).
- Lưu trên PC: `~/.pygg-sync/task-queue.sqlite` (task + session nối tiếp của mỗi thư mục). Task đã xong giữ 1 giờ.

## Dữ liệu qua relay

- Heartbeat `queues: [{workspaceId, paused, reason, resumeAt, tasks:[{taskId, position, state, preview, createdAt, updatedAt}]}]`; `preview` ≤200 ký tự, một dòng, đã che chuỗi giống bí mật. Prompt đầy đủ chỉ đi một lần trong lệnh `enqueue` (xoá khỏi relay khi giao).
- Lệnh: `enqueue {workspaceId, prompt}`, `cancel {taskId}`, `move {taskId, position}`, `pause|resume {workspaceId}`; lỗi thêm `unknown_task`, `limit`.
- Activity: `task_finished {ok, state, workspaceId}`, `queue_done {workspaceId}` — không có nội dung prompt. Push: "A queued task failed — the queue is paused." / "Your task queue is done."

## Kiểm chứng

`native/agent/tests/queue.rs` (thứ tự, một session, lỗi → dừng → Resume, rate limit → giờ reset, khởi động lại → gián đoạn, huỷ/đổi thứ tự, giới hạn, preview đã che), `tests/remote-control.test.mjs` (lệnh hợp lệ, activity không chứa prompt).
