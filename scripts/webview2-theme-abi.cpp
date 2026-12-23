// Build with the official WebView2 SDK include directory from an x64 or
// ARM64 Visual Studio developer command prompt, for example:
// cl /nologo /EHsc /I"<SDK>\build\native\include" scripts\webview2-theme-abi.cpp
// Run webview2-theme-abi.exe. No WebView2 runtime or COM startup is needed.
#define CINTERFACE
#include <windows.h>
#include <WebView2.h>
#include <cstddef>
#include <cstdio>

#define SLOT(type, member) \
    static_assert(offsetof(type, member) % sizeof(void*) == 0, "unaligned vtable member"); \
    std::printf(#type "." #member "=%zu\n", offsetof(type, member) / sizeof(void*))

int main()
{
    std::printf("pointer-bytes=%zu\n", sizeof(void*));
    SLOT(ICoreWebView2_13Vtbl, get_Profile);
    SLOT(ICoreWebView2ProfileVtbl, get_PreferredColorScheme);
    SLOT(ICoreWebView2ProfileVtbl, put_PreferredColorScheme);
    std::printf("AUTO=%d\n", static_cast<int>(COREWEBVIEW2_PREFERRED_COLOR_SCHEME_AUTO));
    std::printf("LIGHT=%d\n", static_cast<int>(COREWEBVIEW2_PREFERRED_COLOR_SCHEME_LIGHT));
    std::printf("DARK=%d\n", static_cast<int>(COREWEBVIEW2_PREFERRED_COLOR_SCHEME_DARK));
    return 0;
}
