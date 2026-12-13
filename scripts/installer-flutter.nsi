Unicode true
!include "MUI2.nsh"

!ifndef APP_VERSION
  !define APP_VERSION "0.3.0"
!endif
!ifndef SOURCE_DIR
  !define SOURCE_DIR "D:\InkLayerBuild\stage"
!endif
!ifndef OUT_FILE
  !define OUT_FILE "D:\InkLayerBuild\InkLayer_0.3.0_x64-setup.exe"
!endif
!ifndef ICON_FILE
  !define ICON_FILE "D:\InkLayerBuild\app.ico"
!endif

Name "InkLayer"
OutFile "${OUT_FILE}"
InstallDir "$LOCALAPPDATA\Programs\InkLayer"
InstallDirRegKey HKCU "Software\InkLayer" "InstallDir"
RequestExecutionLevel user
SetCompressor /SOLID lzma
CRCCheck on
XPStyle on
ManifestDPIAware true

VIProductVersion "${APP_VERSION}.0"
VIAddVersionKey /LANG=2052 "ProductName" "InkLayer"
VIAddVersionKey /LANG=2052 "FileDescription" "InkLayer 原生 PDF 手写客户端"
VIAddVersionKey /LANG=2052 "FileVersion" "${APP_VERSION}"
VIAddVersionKey /LANG=2052 "ProductVersion" "${APP_VERSION}"
VIAddVersionKey /LANG=2052 "CompanyName" "InkLayer"
VIAddVersionKey /LANG=2052 "LegalCopyright" "Apache-2.0"

!define MUI_ABORTWARNING
!define MUI_ICON "${ICON_FILE}"
!define MUI_UNICON "${ICON_FILE}"
!define MUI_FINISHPAGE_RUN "$INSTDIR\inklayer_flutter.exe"
!define MUI_FINISHPAGE_RUN_TEXT "启动 InkLayer"

!insertmacro MUI_PAGE_WELCOME
!insertmacro MUI_PAGE_DIRECTORY
!insertmacro MUI_PAGE_INSTFILES
!insertmacro MUI_PAGE_FINISH
!insertmacro MUI_UNPAGE_CONFIRM
!insertmacro MUI_UNPAGE_INSTFILES
!insertmacro MUI_LANGUAGE "SimpChinese"
!insertmacro MUI_LANGUAGE "English"

Section "InkLayer" SecMain
  SectionIn RO
  SetShellVarContext current
  SetOutPath "$INSTDIR"
  File /r "${SOURCE_DIR}\*.*"

  WriteUninstaller "$INSTDIR\uninstall.exe"
  CreateDirectory "$SMPROGRAMS\InkLayer"
  CreateShortCut "$SMPROGRAMS\InkLayer\InkLayer.lnk" "$INSTDIR\inklayer_flutter.exe"
  CreateShortCut "$DESKTOP\InkLayer.lnk" "$INSTDIR\inklayer_flutter.exe"

  ; Native inklayer://open?... handler. The runner forwards a warm link to the
  ; existing process through WM_COPYDATA; cold starts receive it through argv.
  WriteRegStr HKCU "Software\Classes\inklayer" "" "URL:InkLayer Protocol"
  WriteRegStr HKCU "Software\Classes\inklayer" "URL Protocol" ""
  WriteRegStr HKCU "Software\Classes\inklayer\DefaultIcon" "" "$INSTDIR\inklayer_flutter.exe,0"
  WriteRegStr HKCU "Software\Classes\inklayer\shell\open\command" "" '"$INSTDIR\inklayer_flutter.exe" "%1"'

  WriteRegStr HKCU "Software\InkLayer" "InstallDir" "$INSTDIR"
  WriteRegStr HKCU "Software\Microsoft\Windows\CurrentVersion\Uninstall\InkLayer" "DisplayName" "InkLayer"
  WriteRegStr HKCU "Software\Microsoft\Windows\CurrentVersion\Uninstall\InkLayer" "DisplayVersion" "${APP_VERSION}"
  WriteRegStr HKCU "Software\Microsoft\Windows\CurrentVersion\Uninstall\InkLayer" "Publisher" "InkLayer"
  WriteRegStr HKCU "Software\Microsoft\Windows\CurrentVersion\Uninstall\InkLayer" "InstallLocation" "$INSTDIR"
  WriteRegStr HKCU "Software\Microsoft\Windows\CurrentVersion\Uninstall\InkLayer" "DisplayIcon" "$INSTDIR\inklayer_flutter.exe"
  WriteRegStr HKCU "Software\Microsoft\Windows\CurrentVersion\Uninstall\InkLayer" "UninstallString" '"$INSTDIR\uninstall.exe"'
  WriteRegStr HKCU "Software\Microsoft\Windows\CurrentVersion\Uninstall\InkLayer" "QuietUninstallString" '"$INSTDIR\uninstall.exe" /S'
  WriteRegDWORD HKCU "Software\Microsoft\Windows\CurrentVersion\Uninstall\InkLayer" "NoModify" 1
  WriteRegDWORD HKCU "Software\Microsoft\Windows\CurrentVersion\Uninstall\InkLayer" "NoRepair" 1
SectionEnd

Section "Uninstall"
  SetShellVarContext current
  Delete "$SMPROGRAMS\InkLayer\InkLayer.lnk"
  RMDir "$SMPROGRAMS\InkLayer"
  Delete "$DESKTOP\InkLayer.lnk"
  DeleteRegKey HKCU "Software\Microsoft\Windows\CurrentVersion\Uninstall\InkLayer"
  DeleteRegKey HKCU "Software\InkLayer"
  DeleteRegKey HKCU "Software\Classes\inklayer"
  RMDir /r "$INSTDIR"
SectionEnd
