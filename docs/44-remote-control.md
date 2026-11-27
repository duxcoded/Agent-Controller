# Remote control — chạy Claude Code từ điện thoại

Quyết định thiết kế và rủi ro: [ADR 0004](adr/0004-remote-control.md).

## Bật trên PC

- App desktop → **Remote control** → bật công tắc → **Add folder…** chọn thư mục project.
- Hoặc CLI: `pygg-sync remote on`, `pygg-sync workspace add C:\src\my-app --name my-app`, `pygg-sync workspace list`, `pygg-sync workspace remove <id>`, `pygg-sync remote off`.
- Cần Claude Code CLI (`claude.exe` trên PATH hoặc `~/.local/bin`) và đã đăng nhập trên PC.

## Dùng trên điện thoại

Trang PC → **Run on this PC**: chọn thư mục, nhập prompt, Run. Thẻ session hiện trạng thái, tool đang dùng và câu trả lời cuối của Claude; **Continue** gửi prompt tiếp, **Stop** dừng lượt đang chạy. Lời xin quyền hiện như duyệt quyền bình thường (luôn lên điện thoại với session chạy từ điện thoại). Xong việc có push.

## Luồng

```
phone ─POST /v1/commands {deviceId, commandId, type: start|prompt|stop, workspaceId|managedId, prompt}→ relay
agent ─GET /v1/devices/commands (long-poll 12 s, chỉ khi Remote control bật)→ commands
agent → claude -p … --output-format stream-json [--resume <id>] (cwd = thư mục cho phép)
agent ─heartbeat {remoteControl, workspaces[{id,name}], managed[], commandResults[]}→ relay → phone
```

## API relay

- `POST /v1/commands` (viewer) → 202 / 403 `remote_control_off` / 404 `unknown_target` / 409 `duplicate` / 429 `queue_full` / 400.
- `GET /v1/devices` → mỗi PC thêm `remoteControl`, `workspaces`, `managed[{managedId, workspaceId, sessionKey, status, activity, lastMessage, startedAt, updatedAt}]`, `commands[{commandId, type, createdAt, state, error, managedId}]` (lệnh gần đây của chính điện thoại đó).
- `GET /v1/devices/commands` (device) → `{commands:[{commandId, type, workspaceId?, managedId?, prompt?, createdAt, expiresAt}]}`.
- Lỗi lệnh: `disabled`, `unknown_workspace`, `unknown_session`, `busy`, `limit`, `expired`, `failed`.
- Schema relay v9: bảng `commands` (prompt xoá khi giao, giữ kết quả 1 giờ).
