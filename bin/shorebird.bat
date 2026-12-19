@ECHO OFF
REM cspell:words ERRORLEVEL SETLOCAL usebackq
SETLOCAL
WHERE /Q pwsh.exe && (SET ps=pwsh.exe) || WHERE /Q PowerShell.exe && (SET ps=PowerShell.exe) || (
  ECHO Error: pwsh.exe or PowerShell.exe must be in your PATH. 1>&2
  EXIT /B 1
)
SET "bin=%~dp0"
SET SHOREBIRD_SETUP_ONLY=report
SET prebuilt=
SET dart=
SET entry=
FOR /F "tokens=1,* delims=|" %%a IN ('%ps% -NoProfile -ExecutionPolicy Bypass -File "%bin%shorebird.ps1"') DO (
  IF "%%a"=="prebuilt" SET "prebuilt=%bin%cache\shorebird.exe"
  IF "%%a"=="source" (
    SET "FLUTTER_ROOT=%bin%..\flutter"
    SET "dart=%bin%..\flutter\bin\cache\dart-sdk\bin\dart.exe"
    SET "entry=%bin%..\packages\shorebird_cli\bin\shorebird.dart"
  )
  IF "%%a"=="snapshot" (
    SET "dart=%bin%cache\flutter\%%b\bin\cache\dart-sdk\bin\dart.exe"
    SET "entry=%bin%cache\shorebird.snapshot"
  )
)
SET SHOREBIRD_SETUP_ONLY=
IF DEFINED prebuilt GOTO prebuilt
IF NOT DEFINED dart EXIT /B 2
REM Upgrade rewrites this file. Read the command and exit status together.
"%dart%" --disable-dart-dev --packages="%bin%..\.dart_tool\package_config.json" "%entry%" %* & CALL EXIT /B %%ERRORLEVEL%%
:prebuilt
"%prebuilt%" %* & CALL EXIT /B %%ERRORLEVEL%%
