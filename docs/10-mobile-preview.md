# Mobile preview v0.0.3

Added standalone device management (real snapshot search/filter/details), getting-started flow, notification inbox with explicit sample-only read state, and session detail conversation/activity. Preview approval actions are simulated in local screen state; composer adds local drafts, never sends remote commands. The real relay remains localhost-only. No provider adapters, database, push, cloud or QR behavior changed.

The new pages share the existing Material 3/Riverpod/GoRouter components. Future integration should replace preview models via a separate live event repository; never treat local draft or preview approval as a real command receipt. Native scaffolding and emulator/device visual tests remain pending. 
