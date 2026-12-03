#lang racket/base

(require rackunit
         racket/file
         racket/string
         (only-in glaze-cli/private/build-command parse-replace-upgrade-codes)
         glaze/private/windows-installer-metadata)

(test-case "Windows upgrade identity is stable and application-specific"
  (define identifier "com.acme.demo")
  (define first (stable-upgrade-code identifier))
  (check-equal? first (stable-upgrade-code identifier))
  (check-not-equal? first (stable-upgrade-code "com.acme.other"))
  (check-true (regexp-match? #px"^\\{[0-9A-F]{8}-[0-9A-F]{4}-[0-9A-F]{4}-[0-9A-F]{4}-[0-9A-F]{12}\\}$"
                             first)))

(test-case "installer templates escape metadata and share the stable identity"
  (define identifier "com.acme.demo")
  (define upgrade-code (stable-upgrade-code identifier))
  (define wxs (windows-wxs "Demo & Tools" (string->path "C:/dist") "1.2.3" "A & B" identifier))
  (check-true (string-contains? wxs "Demo &amp; Tools"))
  (check-true (string-contains? wxs "A &amp; B"))
  (check-true (string-contains? wxs upgrade-code))
  (define nsi (windows-nsis "Demo" (string->path "C:/dist") "1.2.3" "Acme" identifier))
  (check-true (string-contains? nsi "DisplayVersion\" \"1.2.3"))
  (check-true (string-contains? nsi identifier))
  (check-true (regexp-match? #rx"Section \"Install\"[ \t\r\n]+SetRegView 64" nsi)
              "SetRegView is only legal inside a Section")
  (check-false (regexp-match? #rx"admin\r?\nSetRegView" nsi)
               "SetRegView must not sit at script top level"))

(test-case "NSIS fallback has one progress screen and no desktop clutter"
  (define nsi (windows-nsis "Demo" (string->path "C:/dist") "1.2.3" "Acme" "com.acme.demo"))
  (check-true (string-contains? nsi "!include \"MUI2.nsh\""))
  (check-true (string-contains? nsi "MUI_PAGE_INSTFILES"))
  (check-true (string-contains? nsi "MUI_LANGUAGE \"English\""))
  (check-false (string-contains? nsi "Page directory"))
  (check-true (string-contains? nsi "$SMPROGRAMS"))
  (check-equal? (length (regexp-match* #rx"SetShellVarContext all" nsi))
                2
                "both setup and uninstaller must use the all-users Start Menu")
  (check-false (string-contains? nsi "$DESKTOP")))

(test-case "the MSI uses a shorter wizard and nonintrusive Start Menu integration"
  (define identifier "com.acme.demo")
  (define wxs (windows-wxs "Demo" (string->path "C:/dist") "1.2.3" "Acme" identifier))
  (check-true (string-contains? wxs "ui:WixUI Id='WixUI_Minimal'")
              "the shorter wizard must come from the UI extension namespace")
  (check-false (string-contains? wxs "WixUI_InstallDir")
               "the default must not ask for a redundant installation directory")
  (check-true (string-contains? wxs "xmlns:ui='http://wixtoolset.org/schemas/v4/wxs/ui'"))
  (check-false (string-contains? wxs "WIXUI_INSTALLDIR")
               "the minimal wizard must not reference an install-directory dialog")
  (check-true (string-contains? wxs "WIXUI_EXITDIALOGOPTIONALCHECKBOXTEXT' Value='Launch Demo'")
              "the finish page must offer launching the app")
  (check-true (string-contains? wxs "WixShellExecTarget' Value='[INSTALLDIR]Demo.exe'"))
  (check-true (string-contains? wxs "DllEntry='WixShellExec'")
              "the launch action must come from the Util extension")
  (check-true
   (string-contains? wxs "WIXUI_EXITDIALOGOPTIONALCHECKBOX = 1 and NOT (REMOVE = &quot;ALL&quot;)")
   "offer launch on fresh install/repair, never on full uninstall")
  (check-true (string-contains? wxs "StartMenuApplicationShortcut")
              "a start-menu shortcut must be authored")
  (check-false (string-contains? wxs "DesktopShortcutComponent")
               "desktop icons must not be created without consent")
  (check-false (string-contains? wxs "DesktopFolder"))
  (check-true (string-contains? wxs "Root='HKLM'")
              "machine-scoped MSI components must not write to elevated HKCU")
  (check-false (string-contains? wxs "Root='HKCU'"))
  (check-false (string-contains? wxs "WixUILicenseRtf")
               "wizard bitmaps and license stay unauthored when unconfigured"))

(test-case "Windows MSI reuses the application's icon in Installed Apps"
  (define plain (windows-wxs "Demo" (string->path "C:/dist") "1.2.3" "Acme" "com.acme.demo"))
  (define branded
    (windows-wxs "Demo"
                 (string->path "C:/dist")
                 "1.2.3"
                 "Acme"
                 "com.acme.demo"
                 #:icon-ico (string->path "C:/assets/app.ico")))
  (check-false (string-contains? plain "ARPPRODUCTICON"))
  (check-true (string-contains? branded "Icon Id='GlazeAppIcon.ico' SourceFile='C:/assets/app.ico'"))
  (check-true (string-contains? branded "Property Id='ARPPRODUCTICON' Value='GlazeAppIcon.ico'")))

(test-case "the MSI takes over products of another installer family"
  (define legacy "{D828976E-2BC4-5296-A277-674B7AE6F9A7}")
  (define plain (windows-wxs "Demo" (string->path "C:/dist") "1.2.3" "Acme" "com.acme.demo"))
  (check-false (string-contains? plain "<Upgrade ")
               "no related-product rows unless one is configured")
  (define wxs
    (windows-wxs "Demo"
                 (string->path "C:/dist")
                 "1.2.3"
                 "Acme"
                 "com.acme.demo"
                 #:replace-upgrade-codes (list legacy "0f1e2d3c-4b5a-6978-8796-a5b4c3d2e1f0")))
  (check-true (string-contains? wxs "<Upgrade Id='{D828976E-2BC4-5296-A277-674B7AE6F9A7}'>")
              "each configured UpgradeCode becomes its own Upgrade element")
  (check-true
   (string-contains?
    wxs
    "<UpgradeVersion Minimum='0.0.0' IncludeMinimum='yes' Property='GLAZE_REPLACED_PRODUCT_1' />")
   "any version of the other family is detected: the new stack may have restarted numbering below it")
  (check-true (string-contains? wxs "Property='GLAZE_REPLACED_PRODUCT_2' />")
              "the property is per family so each list element is kept")
  (check-true
   (string-contains? wxs "<Upgrade Id='{0F1E2D3C-4B5A-6978-8796-A5B4C3D2E1F0}'>")
   "a bare or lower-case GUID is normalized to the braced upper-case form Windows Installer compares")
  (check-false (string-contains? wxs "0f1e2d3c") "the input spelling must not leak into the package")
  (check-true (string-contains? wxs "<MajorUpgrade ")
              "the package's own family still upgrades through MajorUpgrade")
  (check-exn exn:fail:contract?
             (lambda ()
               (windows-wxs "Demo"
                            (string->path "C:/dist")
                            "1.2.3"
                            "Acme"
                            "com.acme.demo"
                            #:replace-upgrade-codes '("not-a-guid")))
             "a malformed UpgradeCode is a contract error, not a silent skip"))

(test-case "the replace-upgrade-code parser keeps every occurrence in order"
  (check-equal?
   (parse-replace-upgrade-codes
    '("--installer" "--replace-upgrade-code" "{A}" "--version" "1" "--replace-upgrade-code" "{B}"))
   '("{A}" "{B}"))
  (check-equal? (parse-replace-upgrade-codes '("--installer")) '()))

(test-case "configured wizard assets ride in through WixVariables"
  (define wxs
    (windows-wxs "Demo"
                 (string->path "C:/dist")
                 "1.2.3"
                 "Acme"
                 "com.acme.demo"
                 #:license-rtf (string->path "C:/branding/license.rtf")
                 #:banner-bmp (string->path "C:/branding/banner.bmp")
                 #:dialog-bmp (string->path "C:/branding/dialog.bmp")))
  (check-true (string-contains? wxs
                                "WixVariable Id='WixUILicenseRtf' Value='C:/branding/license.rtf'"))
  (check-true (string-contains? wxs "WixVariable Id='WixUIBannerBmp' Value='C:/branding/banner.bmp'"))
  (check-true (string-contains? wxs
                                "WixVariable Id='WixUIDialogBmp' Value='C:/branding/dialog.bmp'")))

(test-case "the license RTF renderer stays ASCII with unicode escapes"
  (define rtf (text->rtf "Demo License\nsecond line with ünïcode ✓\ttabbed"))
  (check-true (string-prefix? rtf "{\\rtf1\\ansi") "the generated license must be RTF")
  (check-true (string-contains? rtf "Demo License\\par")
              "license line breaks must become RTF paragraph breaks")
  (check-true (string-contains? rtf "\\u252?")
              "non-ASCII license characters must become unicode escapes")
  (check-false (string-contains? rtf "ünïcode")
               "the generated RTF must stay ASCII so WiX never re-decodes it")
  (check-true (string-contains? rtf "\\tab ") "tabs must render as RTF tab escapes"))

(test-case "the repository license text renders automatically"
  (define root (make-temporary-file "glaze-installer-test-~a" 'directory))
  (call-with-output-file (build-path root "LICENSE")
                         #:exists 'truncate/replace
                         (lambda (out) (display "Demo License Text\n" out)))
  (check-equal? (project-license-text root) "Demo License Text\n")
  (check-false (project-license-text (build-path root "missing")))
  (delete-directory/files root))

(test-case "the DMG layout script addresses the resolved disk and both icons"
  (define script (dmg-style-applescript "Smoke App" "Smoke.app"))
  (check-true (string-contains? script "tell disk \"Smoke App\"")
              "the script must address the volume by name")
  (check-true
   (regexp-match?
    #rx"set background picture of theViewOptions to file \"[.]background:background[.]png\""
    script)
   "the background must come from the hidden .background folder")
  (check-true (string-contains? script "set position of item \"Smoke.app\" of container window")
              "the bundle icon must be positioned")
  (check-true (string-contains? script "set position of item \"Applications\" of container window")
              "the Applications link must be positioned")
  (check-true (string-contains? script "set bounds of container window to {200, 120, 860, 520}")
              "the window must match the branded background geometry")
  (check-true (string-contains? script "set statusbar visible of container window to false")
              "the item-count status bar must stay out of the artwork")
  (check-true (regexp-match? #rx"tell disk \"Smoke \\\\\"App\\\\\"\""
                             (dmg-style-applescript "Smoke \"App\"" "Smoke.app"))
              "quotes in display names must be AppleScript-escaped"))

(test-case "Waybill NSIS output override changes only the installer output line"
  (define dist (string->path "C:/dist"))
  (define legacy (windows-nsis "Demo" dist "1.2.3" "Acme" "com.acme.demo"))
  (define delegated
    (windows-nsis "Demo" dist "1.2.3" "Acme" "com.acme.demo"
                  #:waybill-output? #t))
  (check-true (string-contains? delegated "OutFile \"${WAYBILL_OUTPUT}\""))
  (check-false (string-contains? legacy "${WAYBILL_OUTPUT}"))
  (check-equal? (regexp-replace #rx"OutFile [^\n]*" legacy "OutFile")
                (regexp-replace #rx"OutFile [^\n]*" delegated "OutFile")))
