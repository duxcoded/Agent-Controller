# 01 — Product plan

Status: Draft v0.1 · 2026-11-25

## Vision

Pygg Sync — Your AI works. Wherever you are.

User để PC chạy AI coding agent, đi ra ngoài vẫn biết agent đang làm gì, xử lý yêu cầu và giao thêm công việc mà không cần remote desktop. Tối đa hóa công việc hữu ích trên subscription đã mua, không tiêu token bằng mọi giá và không né giới hạn nhà cung cấp.

## Confirmed scope

- Tên Pygg Sync; sản phẩm độc lập hoàn toàn với Pygg.
- Claude Code và Codex là hai provider P0; adapter mở rộng về sau.
- iOS/Android mobile; PC Windows/macOS/Linux (hỗ trợ thực tế theo từng milestone).
- OSS self-hosted miễn phí và Cloud managed trả phí.
- Cloud có Web Dashboard; landing page công khai bắt buộc cho cả hai edition.
- Không phát triển chatbot, IDE, remote desktop, model router hay hệ thống inference riêng.

## Personas and scenarios

| Persona | Job to be done |
| --- | --- |
| Solo developer | Ra ngoài khi PC vẫn đang code; nhận push và trả lời agent |
| Power user | Nhiều project, session, PC; biết chỗ nào đang chờ và quota còn lại |
| Self-hosting developer | Kiểm soát dữ liệu, server, kết nối |
| Cloud subscriber | Kết nối nhanh, không vận hành server; quản lý từ mobile và web |

Kịch bản chuẩn: cài desktop agent → pair bằng QR → thấy máy online → tạo/quan sát phiên Claude hoặc Codex → nhận yêu cầu approval → xem chi tiết và xác nhận → agent tiếp tục → nhận thông báo hoàn thành → giao task kế tiếp. PC phải hoạt động, không sleep và có mạng.

## Functional requirements

| ID | Requirement | Priority |
| --- | --- | --- |
| FR-01 | Device pairing, online/offline/last seen, revoke | P0 |
| FR-02 | Session listing, current task, state, timeline, output | P0 |
| FR-03 | Start managed session, send prompt, interrupt, resume nếu provider hỗ trợ | P0 |
| FR-04 | Review/approve/deny permission, answer questions | P0 |
| FR-05 | Push khi waiting, failure, completion, offline | P0 |
| FR-06 | Usage/quota/reset với provenance và độ mới; unknown nếu không có | P0 |
| FR-07 | Task queue thủ công, cancel/reorder, chạy lần lượt khi đủ điều kiện | P1 |
| FR-08 | Project grouping, git diff read-only, build/test summary | P1 |
| FR-09 | Web dashboard cho Cloud; OSS mobile + desktop + server | P1 |
| FR-10 | Landing, install guide, docs, release/download links | P0 |
| FR-11 | Multi-agent dependency workflow, quota-aware scheduling | P2 |
| FR-12 | Team RBAC, analytics, billing | Cloud later |

## Success measures (targets, not measured)

- First pairing ≤ 2 phút sau khi cài agent, trên môi trường hỗ trợ.
- P95 event delivery online ≤ 2 giây; push target ≤ 10 giây, subject to OS/network.
- Không mất lệnh đã xác nhận; reconnect không tạo side effect trùng.
- Đo waiting-for-user duration, useful completion count, time-to-response, reconnect success; không dùng token burned làm KPI thành công.
- Local task vẫn chạy khi app/relay offline.

## Non-goals and guardrails

Không mặc định auto-approve, không bypass sandbox hay provider quota, không upload toàn bộ source, không yêu cầu Cloud giữ API key của AI. Không quảng cáo kiểm soát mọi session đã chạy nếu adapter chưa chứng minh được. Không tự động chạy task vô hạn; stop switch, giới hạn thời gian/attempt và budget do user đặt.
