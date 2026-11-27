# ADR 0001 — M0 foundation

Status: accepted for development spike, not production.

Use dependency-free Node 22 ESM modules first to exercise protocol and relay without installation overhead. Transition to typed TS/Fastify when M1 requirements justify it; wire contract stays versioned. Flutter mobile shell and static landing are separate apps. Cloud stays a separate private deployment/codebase. Use loopback-only HTTP and a shared dev secret solely for the single-user integration harness; no remote exposure, no session content, no commands. Replace this with per-device enrollment and secure transport before any physical-phone/remote use. In-memory relay state is disposable; durable persistence is a gate for M1.

Threats: shared secret grants all development metadata, same-host malicious processes may inspect environment, LAN/public exposure leaks credentials, and provider detection is not authorization. Mitigations: loopback-only bind and client, no redirects, no real AI credentials, strict payload validation, bounded devices and body, no provider execution, explicit development labels. Production threat model, crypto review, pairing/rotation/revocation and persistence remain blocking.
