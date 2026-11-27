# Local validation handoff

Current code: local discovery + SQLite + optional six provider observer bridges + relay snapshots + mobile foreground refresh. No native mobile scaffold yet, no public networking. Do not expose dev ports.

1. Node 22.13+; npm test; npm run native:probe.
2. Set distinct random development relay and collector tokens in trusted local terminals. Start npm run dev:server, then npm run native:agent. npm run native:doctor should show both endpoints reachable.
3. Run setup plan for one installed provider/host with the actual hook shell. Back up settings; merge the minimal entries only; preserve existing hooks. Verify provider trust prompt and restart environment if needed. Follow docs/17-hook-connectors.md.
4. Start a harmless local test session and observe one prompt, response boundary, interruption where supported; check the tool's normal permission behavior. Doctor counts and mobile observed cards should change. Do not use real sensitive code or prompts in initial test. Check offline/restart/stale behavior.
5. Remove test hooks and verify no settings damage. Record exact provider version, host, hook event coverage, neutral output, latency and edge cases in compatibility matrix. Windsurf legacy and Devin Local are different contracts; Kiro IDE needs stable session ID evidence before integration.
6. Flutter: review/generate native platform scaffold, pub get/analyze/test and same-host emulator. Debug-only network exceptions if required; never release cleartext. Check Home, Sessions, Devices, preview isolation, theme and navigation. Landing: npm run dev:landing, test responsive sizes and guide.
7. No production claims until local validation and security review. No remote commands, account usage polling, QR pairing, durable relay, E2EE, push or cloud dashboard implemented in this batch.

Build and CI deliberately left for project owner. All checks above are instructions, not completed test results.
