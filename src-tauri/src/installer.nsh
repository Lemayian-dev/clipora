!macro NSIS_HOOK_POSTINSTALL
  CreateShortCut "$DESKTOP\Clipora.lnk" "$INSTDIR\${MAIN_BINARY_NAME}.exe"
  CreateShortCut "$SMPROGRAMS\Clipora.lnk" "$INSTDIR\${MAIN_BINARY_NAME}.exe"
!macroend
