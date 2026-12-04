; Pygg Sync NSIS hooks.
; Claude Code / Cursor / Codex start pygg-sync-hook.exe on every tool call, and the
; background agent may be running, so the runtime binaries can be in use while
; an update installs. Windows refuses to overwrite a running .exe but allows
; renaming it, so move the old copies aside first; new hook calls pick up the new
; file immediately.
;
; The agent is different: a renamed agent would keep running the old version until
; the next sign-in. So stop it before copying and start the new one afterwards, but
; only if it was running. Monitoring is fail-open, so AI agents are unaffected by
; the short gap. Phone-started Claude runs end with the agent (job object).
Var PyggSyncAgentWasRunning

Var PyggSyncAside

; A `.old` copy from the previous update can still be running (a hook waiting for a phone answer
; for up to 5 minutes), so it cannot be deleted; use the next free `.oldN` name instead of failing
; with a "cannot write" dialog.
!macro PYGG_SYNC_MOVE_ASIDE NAME
  Delete "$INSTDIR\runtime\${NAME}.old"
  Delete "$INSTDIR\runtime\${NAME}.old2"
  Delete "$INSTDIR\runtime\${NAME}.old3"
  IfFileExists "$INSTDIR\runtime\${NAME}" 0 +7
    StrCpy $PyggSyncAside "$INSTDIR\runtime\${NAME}.old"
    IfFileExists $PyggSyncAside 0 +2
      StrCpy $PyggSyncAside "$INSTDIR\runtime\${NAME}.old2"
    IfFileExists $PyggSyncAside 0 +2
      StrCpy $PyggSyncAside "$INSTDIR\runtime\${NAME}.old3"
    Rename "$INSTDIR\runtime\${NAME}" $PyggSyncAside
!macroend

!macro NSIS_HOOK_PREINSTALL
  StrCpy $PyggSyncAgentWasRunning "0"
  nsExec::ExecToStack 'cmd /c tasklist /FI "IMAGENAME eq pygg-sync-agent.exe" /NH | find /I "pygg-sync-agent.exe"'
  Pop $0
  Pop $1
  StrCmp $0 "0" 0 +3
    StrCpy $PyggSyncAgentWasRunning "1"
    nsExec::ExecToStack 'taskkill /F /IM pygg-sync-agent.exe'
  !insertmacro PYGG_SYNC_MOVE_ASIDE "pygg-sync-hook.exe"
  ; A remote desktop session helper can outlive the agent by a moment.
  !insertmacro PYGG_SYNC_MOVE_ASIDE "pygg-sync-desk.exe"
  ; The agent is stopped, so it is overwritten in place: if the install aborts later, the
  ; old agent is still there and still starts. Only a file still locked after the kill
  ; (the process has not exited yet) is moved aside. The desktop app puts a `.old` copy
  ; back if an aborted install left the agent missing.
  Sleep 1500
  Delete "$INSTDIR\runtime\pygg-sync-agent.exe.old"
  IfFileExists "$INSTDIR\runtime\pygg-sync-agent.exe" 0 pygg_agent_free
    FileOpen $2 "$INSTDIR\runtime\pygg-sync-agent.exe" a
    StrCmp $2 "" 0 pygg_agent_writable
      Rename "$INSTDIR\runtime\pygg-sync-agent.exe" "$INSTDIR\runtime\pygg-sync-agent.exe.old"
      Goto pygg_agent_free
    pygg_agent_writable:
    FileClose $2
  pygg_agent_free:
!macroend

!macro NSIS_HOOK_POSTINSTALL
  ; Best effort: succeeds once the old processes have exited, otherwise the
  ; leftovers are removed on the next update.
  Delete "$INSTDIR\runtime\pygg-sync-hook.exe.old"
  Delete "$INSTDIR\runtime\pygg-sync-hook.exe.old2"
  Delete "$INSTDIR\runtime\pygg-sync-hook.exe.old3"
  Delete "$INSTDIR\runtime\pygg-sync-desk.exe.old"
  Delete "$INSTDIR\runtime\pygg-sync-desk.exe.old2"
  Delete "$INSTDIR\runtime\pygg-sync-desk.exe.old3"
  Delete "$INSTDIR\runtime\pygg-sync-agent.exe.old"
  StrCmp $PyggSyncAgentWasRunning "1" 0 +2
    Exec '"$INSTDIR\runtime\pygg-sync-agent.exe" --spawn'
!macroend

; No PREUNINSTALL: Tauri also runs the old uninstaller when the user upgrades by running the new
; installer, so stopping the agent or removing hooks there would break every such upgrade. To take
; the hooks out, use the desktop app (AI agents, Remove) or `pygg-sync-desktop.exe --uninstall-hooks`
; before uninstalling; leftover hooks fail open.


!macro NSIS_HOOK_POSTUNINSTALL
  Delete /REBOOTOK "$INSTDIR\runtime\pygg-sync-hook.exe.old"
  Delete /REBOOTOK "$INSTDIR\runtime\pygg-sync-hook.exe.old2"
  Delete /REBOOTOK "$INSTDIR\runtime\pygg-sync-hook.exe.old3"
  Delete /REBOOTOK "$INSTDIR\runtime\pygg-sync-desk.exe.old"
  Delete /REBOOTOK "$INSTDIR\runtime\pygg-sync-desk.exe.old2"
  Delete /REBOOTOK "$INSTDIR\runtime\pygg-sync-desk.exe.old3"
  Delete /REBOOTOK "$INSTDIR\runtime\pygg-sync-agent.exe.old"
!macroend
