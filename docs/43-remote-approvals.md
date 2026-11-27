# Remote approvals — duyệt quyền Claude Code từ điện thoại

Quyết định thiết kế: [ADR 0003](adr/0003-remote-approvals.md).

## Dùng

1. Trên điện thoại, bật **Away** cho PC (Home hoặc chi tiết PC).
2. Khi Claude Code trên PC xin quyền (ví dụ chạy lệnh Bash), điện thoại nhận push "An agent is waiting for your approval" và hiện thẻ duyệt: tool, lệnh/đường dẫn rút gọn, đếm ngược 5 phút.
3. Bấm **Allow** hoặc **Deny**. PC nhận trong vài giây (heartbeat 2 s khi có yêu cầu chờ).
4. Không trả lời trong 5 phút → Claude Code hỏi trên PC như bình thường.
4b. Khi Away bật, mỗi lượt agent chạy xong (running → idle) gửi push "An agent finished its work." (không gửi khi Away tắt, để không làm phiền lúc ngồi ở PC).
5. Đang ngồi ở PC (có dùng bàn phím/chuột trong 60 s) → lời xin quyền luôn hỏi trên PC ngay, dù Away bật. Về hẳn: bấm **I'm back** trong app desktop hoặc tắt Away trên điện thoại.

## Luồng

```
Claude Code ─PermissionRequest→ pygg-sync-hook ─POST /v1/approvals (long-poll ≤300 s)→ agent
agent ─heartbeat {approvals[]}→ relay ─GET /v1/devices→ phone
phone ─POST /v1/approvals/decide→ relay ─heartbeat reply {decisions, away}→ agent → hook → {"hookSpecificOutput":{…"decision":{"behavior":"allow"}}}
```

- Away tắt, relay không phản hồi ≥60 s, hoặc PC có người dùng trong 60 s: agent trả `204` ngay, hook in `{}`.
- Session đi tiếp (tool chạy, turn mới, kết thúc) → yêu cầu chờ bị huỷ (đã trả lời trên PC).

## API

Relay (viewer token):
- `GET /v1/devices` → mỗi PC có `approvals: [{approvalId, sessionKey, tool, summary, createdAt, expiresAt}]` (chỉ đang chờ) và `away: {on, changedAt}`.
- `POST /v1/approvals/decide` body đúng `{deviceId, approvalId, behavior: "allow"|"deny"}` → 200 / 404 `approval_unavailable` / 409 `already_decided`.
- `PUT /v1/devices/away` body đúng `{deviceId, on}` → `{away}`.

Relay (device token): heartbeat có thể kèm `approvals` (≤8) và `away` (chỉ ngay sau thay đổi trên PC); phản hồi `{accepted, protocol, decisions, away}`.

Agent local (collector token): `POST /v1/approvals`, `GET /v1/away`, `PUT /v1/away {"on":false}`.

## Riêng tư và bảo mật

Tóm tắt lệnh đi qua relay (không E2EE) và chỉ nằm trong heartbeat mới nhất; activity chỉ ghi `approval_decided {behavior, tool}`. Viewer bị thu hồi mất quyền duyệt ngay. Schema relay v6 thêm `approval_decisions` (giữ 1 giờ) và `device_away`.

## Chưa làm

AskUserQuestion (trả lời câu hỏi), Cursor/Codex, "luôn cho phép" (updatedPermissions), E2EE cho tóm tắt.

## Câu hỏi (AskUserQuestion)

Khi Away bật, câu hỏi nhiều lựa chọn của Claude (1–4 câu, mỗi câu 1–6 lựa chọn) cũng lên điện thoại. Chỉ câu hỏi, tiêu đề, nhãn và mô tả lựa chọn (đã che chuỗi giống bí mật) rời PC; input gốc ở lại trong hook. Điện thoại gửi `answers` {câu hỏi: nhãn, chọn nhiều nối bằng ", "}; relay chỉ nhận khi khớp đúng các lựa chọn; hook trả `allow` kèm `updatedInput` = input gốc + `answers`. Câu hỏi vượt giới hạn (nhãn > 60 ký tự, nhãn có dấu phẩy, nội dung bị che) → hỏi trên PC. Chưa hỗ trợ câu trả lời tự do ("Other"). Schema relay v8 thêm cột `answers`.

## PC mất kết nối

Relay coi PC offline khi không có heartbeat 120 s, ghi một activity `device_offline {lastSeen, active}` cho mỗi lần im lặng, và gửi push "A PC with your agents went offline." khi lúc đó có agent đang chạy/chờ hoặc PC đang Away.

## Codex và Cursor (2026-11-25)

- **Codex**: Install ghi `~/.codex/hooks.json` (SessionStart, UserPromptSubmit, PostToolUse, PermissionRequest 330 s, Stop, Interrupt, SessionEnd). Codex 0.163 chạy hook bằng PowerShell trên Windows (đã thử) nên lệnh dùng dạng fail-open `& '<hook>' codex terminal; exit 0`. **Codex yêu cầu user tin cậy (trust) hook mới** qua `/hooks` trước khi chạy; Pygg Sync không bỏ qua bước này. PermissionRequest của Codex dùng cùng schema quyết định với Claude; lệnh dạng mảng được nối, `apply_patch` hiện danh sách file.
- **Cursor**: hook `beforeShellExecution`/`beforeMCPExecution` (timeout 330, `failClosed: true`) **chỉ có mặt khi Away bật** — agent thêm/gỡ khi Away đổi, nên Cursor ở PC không bị ảnh hưởng. Khi Away bật, mọi lệnh shell/MCP của Cursor hỏi điện thoại (Cursor không cho biết lệnh nào nó tự cho phép); không có câu trả lời → `{"permission":"ask"}` (Cursor hỏi trên PC).
- Thẻ duyệt trên điện thoại có `provider` (claude-code/codex/cursor).
