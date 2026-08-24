INECTRA Production Monitor 2.1
================================

Bootstrap once on every CNC computer by running as the normal INECTRA user:

0 ЗАПУСТИТЬ СЕЙЧАС - ИСПРАВЛЕНИЕ АВТООБНОВЛЕНИЯ 2.1.1.bat

The installed supervisor checks the central release manifest every five minutes,
validates SHA-256 and PowerShell syntax, updates the local collector, restarts a
stale collector, and reports its own heartbeat.

Allowed remote commands are strictly limited to:
- UPDATE_NOW
- RESTART_CLIENT
- CAPTURE_SCREEN
- DIAGNOSTIC
- REPAIR_UPDATE_CHANNEL

Arbitrary command lines are not accepted. No COM port is opened and no controller
command is sent.

Central data:
\\192.168.31.185\УП\_INECTRA_MONITOR

Release source:
\\192.168.31.185\УП\_INECTRA_MONITOR\_CLIENT_RELEASE

Local installation:
%LOCALAPPDATA%\InectraProductionClient

Client release: 2.1.2
Supervisor: 1.0.2
