Unicode true
!include "MUI2.nsh"

!ifndef APP_VERSION
  !define APP_VERSION "0.4.46"
!endif
!ifndef SOURCE_DIR
  !define SOURCE_DIR "D:\VesselPDFBuild\stage"
!endif
!ifndef OUT_FILE
  !define OUT_FILE "D:\VesselPDFBuild\VesselPDF_0.4.46_x64-setup.exe"
!endif
!ifndef ICON_FILE
  !define ICON_FILE "D:\VesselPDFBuild\app.ico"
!endif

Name "Vessel PDF"
OutFile "${OUT_FILE}"
InstallDir "$LOCALAPPDATA\Programs\Vessel PDF"
InstallDirRegKey HKCU "Software\Vessel PDF" "InstallDir"
RequestExecutionLevel user
SetCompressor /SOLID lzma
CRCCheck on
XPStyle on
ManifestDPIAware true

VIProductVersion "${APP_VERSION}.0"
VIAddVersionKey /LANG=2052 "ProductName" "Vessel PDF"
VIAddVersionKey /LANG=2052 "FileDescription" "Vessel PDF 原生 PDF 手写客户端"
VIAddVersionKey /LANG=2052 "FileVersion" "${APP_VERSION}"
VIAddVersionKey /LANG=2052 "ProductVersion" "${APP_VERSION}"
VIAddVersionKey /LANG=2052 "CompanyName" "Vessel PDF"
VIAddVersionKey /LANG=2052 "LegalCopyright" "Apache-2.0"

!define MUI_ABORTWARNING
!define MUI_ICON "${ICON_FILE}"
!define MUI_UNICON "${ICON_FILE}"
!define MUI_FINISHPAGE_RUN "$INSTDIR\inklayer_flutter.exe"
!define MUI_FINISHPAGE_RUN_TEXT "启动 Vessel PDF"

!insertmacro MUI_PAGE_WELCOME
!insertmacro MUI_PAGE_DIRECTORY
!insertmacro MUI_PAGE_INSTFILES
!insertmacro MUI_PAGE_FINISH
!insertmacro MUI_UNPAGE_CONFIRM
!insertmacro MUI_UNPAGE_INSTFILES
!insertmacro MUI_LANGUAGE "SimpChinese"
!insertmacro MUI_LANGUAGE "English"

Section "Vessel PDF" SecMain
  SectionIn RO
  SetShellVarContext current
  SetOutPath "$INSTDIR"
  File /r "${SOURCE_DIR}\*.*"

  ; Migrate an existing InkLayer-era install so the user does not end up with
  ; two copies in Programs. Only the old program directory/registry is removed.
  ReadRegStr $0 HKCU "Software\InkLayer" "InstallDir"
  StrCmp $0 "" migration_done
    Delete "$DESKTOP\InkLayer.lnk"
    RMDir /r "$SMPROGRAMS\InkLayer"
    RMDir /r "$0"
    DeleteRegKey HKCU "Software\Microsoft\Windows\CurrentVersion\Uninstall\InkLayer"
  migration_done:
  DeleteRegKey HKCU "Software\InkLayer"

  WriteUninstaller "$INSTDIR\uninstall.exe"
  CreateDirectory "$SMPROGRAMS\Vessel PDF"
  CreateShortCut "$SMPROGRAMS\Vessel PDF\Vessel PDF.lnk" "$INSTDIR\inklayer_flutter.exe"
  CreateShortCut "$DESKTOP\Vessel PDF.lnk" "$INSTDIR\inklayer_flutter.exe"

  ; Native vesselpdf://open?... handler. The runner forwards a warm link to
  ; the existing process through WM_COPYDATA; cold starts receive it through
  ; argv. The legacy ink layer scheme stays registered for old links.
  WriteRegStr HKCU "Software\Classes\vesselpdf" "" "URL:Vessel PDF Protocol"
  WriteRegStr HKCU "Software\Classes\vesselpdf" "URL Protocol" ""
  WriteRegStr HKCU "Software\Classes\vesselpdf\DefaultIcon" "" "$INSTDIR\inklayer_flutter.exe,0"
  WriteRegStr HKCU "Software\Classes\vesselpdf\shell\open\command" "" '"$INSTDIR\inklayer_flutter.exe" "%1"'
  WriteRegStr HKCU "Software\Classes\inklayer" "" "URL:Vessel PDF Protocol (legacy)"
  WriteRegStr HKCU "Software\Classes\inklayer" "URL Protocol" ""
  WriteRegStr HKCU "Software\Classes\inklayer\DefaultIcon" "" "$INSTDIR\inklayer_flutter.exe,0"
  WriteRegStr HKCU "Software\Classes\inklayer\shell\open\command" "" '"$INSTDIR\inklayer_flutter.exe" "%1"'

  WriteRegStr HKCU "Software\Vessel PDF" "InstallDir" "$INSTDIR"
  WriteRegStr HKCU "Software\Microsoft\Windows\CurrentVersion\Uninstall\Vessel PDF" "DisplayName" "Vessel PDF"
  WriteRegStr HKCU "Software\Microsoft\Windows\CurrentVersion\Uninstall\Vessel PDF" "DisplayVersion" "${APP_VERSION}"
  WriteRegStr HKCU "Software\Microsoft\Windows\CurrentVersion\Uninstall\Vessel PDF" "Publisher" "Vessel PDF"
  WriteRegStr HKCU "Software\Microsoft\Windows\CurrentVersion\Uninstall\Vessel PDF" "InstallLocation" "$INSTDIR"
  WriteRegStr HKCU "Software\Microsoft\Windows\CurrentVersion\Uninstall\Vessel PDF" "DisplayIcon" "$INSTDIR\inklayer_flutter.exe"
  WriteRegStr HKCU "Software\Microsoft\Windows\CurrentVersion\Uninstall\Vessel PDF" "UninstallString" '"$INSTDIR\uninstall.exe"'
  WriteRegStr HKCU "Software\Microsoft\Windows\CurrentVersion\Uninstall\Vessel PDF" "QuietUninstallString" '"$INSTDIR\uninstall.exe" /S'
  WriteRegDWORD HKCU "Software\Microsoft\Windows\CurrentVersion\Uninstall\Vessel PDF" "NoModify" 1
  WriteRegDWORD HKCU "Software\Microsoft\Windows\CurrentVersion\Uninstall\Vessel PDF" "NoRepair" 1
SectionEnd

Section "Uninstall"
  SetShellVarContext current
  Delete "$SMPROGRAMS\Vessel PDF\Vessel PDF.lnk"
  RMDir "$SMPROGRAMS\Vessel PDF"
  Delete "$DESKTOP\Vessel PDF.lnk"
  DeleteRegKey HKCU "Software\Microsoft\Windows\CurrentVersion\Uninstall\Vessel PDF"
  DeleteRegKey HKCU "Software\Vessel PDF"
  DeleteRegKey HKCU "Software\Classes\vesselpdf"
  DeleteRegKey HKCU "Software\Classes\inklayer"
  RMDir /r "$INSTDIR"
SectionEnd
