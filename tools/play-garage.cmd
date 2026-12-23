@echo off
rem One-command local co-op launch into the garage save (host + guest side by side, with PT_Navigator.pak).
powershell -NoProfile -ExecutionPolicy Bypass -File "%~dp0play-local.ps1" -Root "D:\PacificTogetherTest" -Fixture garage %*
