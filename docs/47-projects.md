# Projects (FR-08) — nhóm theo project, git diff chỉ đọc, tóm tắt build/test

## Dữ liệu nào rời PC, khi nào

| Dữ liệu | Khi nào | Ở đâu |
| --- | --- | --- |
| Đường dẫn đầy đủ của thư mục | **Không bao giờ** | Chỉ trong `~/.pygg-sync/projects.sqlite` trên PC (hook → agent local) |
| Tên thư mục, branch, ahead/behind, đường dẫn tương đối của file đổi, số dòng +/− (≤20 file, ≤10 project) | Luôn, khi "Share project status" bật (mặc định) | Heartbeat `projects` |
| Kết quả test/build gần nhất: loại, công cụ, số pass/fail, ok, thời điểm | Như trên | `projects[].lastCheck`; activity `check_finished` |
| Nội dung diff của **một** file | Chỉ khi user bấm xem trên điện thoại | `POST /v1/devices/diffs` → relay giữ 10 phút, chỉ điện thoại đã hỏi đọc được |

Diff ≤20 KB (cắt theo dòng), che chuỗi giống bí mật từng dòng, chỉ cho file đang nằm trong danh sách file đổi (không đọc file tuỳ ý, không `..`). Tắt công tắc (app desktop hoặc `pygg-sync projects off`) → agent không chạy git và không gửi `projects`.

## Git

Agent chạy mỗi 30 giây cho project có sự kiện trong 30 phút: `git status --porcelain=v1 -b` và `git diff --numstat HEAD`; diff theo yêu cầu: `git diff HEAD -- <file>` hoặc `git diff --no-index` cho file mới. Luôn với `--no-optional-locks`, `GIT_OPTIONAL_LOCKS=0`, `GIT_TERMINAL_PROMPT=0`, timeout 5 s; không có lệnh mạng hay ghi.

## Test/build

Hook đọc kết quả lệnh shell mà Claude/Codex đã chạy (không tự chạy gì), nhận `npm|pnpm|yarn|bun test/build`, `node --test`, jest, vitest, `cargo test/build/check/clippy`, `pytest`, `go test/build/vet`, `flutter test/analyze/build`, `dotnet`, `mvn/gradle`, `tsc`; lấy số pass/fail từ output (cargo, node test runner, jest/vitest, pytest, flutter), không gửi output. Push "Tests failed — open Pygg Sync." / "Build failed — …" khi lỗi trong lúc Away hoặc khi PC đang chạy task từ điện thoại.

## API

- Heartbeat `projects: [{projectId (16 hex), name, branch, ahead, behind, files:[{path, status M|A|D|R|?, added, deleted}], moreFiles, lastCheck:{kind, tool, passed, failed, ok, at}|null, updatedAt}]`.
- `POST /v1/commands {type:"diff", projectId, file}` (viewer; không cần Remote control) → agent `POST /v1/devices/diffs {commandId, file, text, truncated}` → điện thoại `GET /v1/diffs/<commandId>` (404 not_ready / 200 / 403 / 410 expired). Schema relay v10.
