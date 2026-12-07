// Nebulist for Windows — the app's own window (a Win32 window showing the interface with WebView2).
#ifndef NEBULIST_WINDOW_H
#define NEBULIST_WINDOW_H

#ifdef __cplusplus
extern "C" {
#endif

/// Opens the window showing `url` (UTF-8) and runs it until it is closed. `dataFolder` (UTF-8) keeps the
/// WebView2 profile. Returns 0 when the window was closed normally, a negative number when WebView2 is not
/// available (the caller then opens another window), and the first failure's HRESULT otherwise.
int nebulist_window_run(const char *url, const char *dataFolder, const char *title);

#ifdef __cplusplus
}
#endif

#endif
