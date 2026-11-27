# Usage / quota (M4, FR-06)

Chỉ dùng nguồn chính thức, không gọi endpoint không công bố. Không có số liệu = "chưa báo cáo", không bao giờ hiện 0.

## Claude Code — status line

Claude Code đưa `rate_limits.five_hour` / `rate_limits.seven_day` (`used_percentage`, `resets_at` giây) vào stdin của lệnh status line cho gói Pro/Max, sau phản hồi API đầu tiên (https://code.claude.com/docs/en/statusline). Mỗi máy chỉ có một lệnh status line, nên Pygg Sync **bọc** lệnh của user:

```
INPUT=$(cat); printf '%s' "$INPUT" | '<hook>' statusline >/dev/null 2>&1; printf '%s' "$INPUT" | { <lệnh cũ>
}
```

- `pygg-sync-hook statusline` gửi số liệu cho agent (`POST /v1/usage`, 350 ms, chỉ khi đổi hoặc mỗi 60 s), không in gì, luôn thoát 0; lệnh cũ chạy như trước và đầu ra giữ nguyên. Chưa có status line → `pygg-sync-hook statusline --print` in `5h 34% · 7d 12%`.
- Fail-open: chạy trong bash của Claude Code; thiếu hook, agent tắt → lệnh cũ vẫn chạy.
- Bật mặc định khi Install; tắt bằng công tắc "Share Claude usage" (app desktop) hoặc `pygg-sync usage off`. Tắt/gỡ cài khôi phục đúng `statusLine` cũ (lưu ở `~/.pygg-sync/statusline.json`).
- Người dùng API key không có `rate_limits` → không có quota Claude.

## Codex — App Server

Agent đọc `account/rateLimits/read` qua `codex app-server` (đã có từ [docs/37](37-codex-quota-pilot.md)) **mỗi 5 phút khi có session Codex trong 30 phút gần đây**, nếu tìm thấy `codex` (PATH hoặc `%LOCALAPPDATA%\Programs\OpenAI\Codex\bin`). Không đọc gì khác; lỗi bỏ qua.

## Relay / điện thoại

Heartbeat `quotas: [Quota]` (một mẫu mỗi provider; slot Codex `primary|secondary`, Claude `five_hour|seven_day`), mẫu cũ hơn 15 phút hoặc PC offline bị bỏ. Trường `quota` (Codex) giữ cho app cũ.
