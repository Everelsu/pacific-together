@echo off
rem 4-player local co-op launch (host + 3 guests in a 2x2 grid; auto-provisions client3/client4 via hardlinks on first run).
powershell -NoProfile -ExecutionPolicy Bypass -File "%~dp0play-local.ps1" -Root "D:\PacificTogetherTest" -Players 4 %*
