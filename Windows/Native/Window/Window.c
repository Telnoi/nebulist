// Nebulist for Windows — the app's own window: a Win32 window with the WebView2 runtime that Windows 10/11
// include (the engine of Edge, without Edge itself). Its title bar takes the colour of the app's top bar.
// Copyright (C) 2026 Bernd Zweverink
// SPDX-License-Identifier: GPL-3.0-or-later

#include "NebulistWindow.h"

#ifdef _WIN32

#define COBJMACROS
// the full Windows headers: WebView2.h needs the COM definitions (objbase.h: `interface`, …)
#include <windows.h>
#include <objbase.h>
#include <dwmapi.h>
#include <stdio.h>
#include <stdlib.h>
#include "WebView2.h"

static HWND window;
static ICoreWebView2Controller *controller;
static ICoreWebView2 *webview;
static wchar_t *startURL;
static HRESULT failure = S_OK;

static wchar_t *wide(const char *s) {
    int n = MultiByteToWideChar(CP_UTF8, 0, s, -1, NULL, 0);
    wchar_t *w = (wchar_t *)calloc((size_t)n + 1, sizeof(wchar_t));
    MultiByteToWideChar(CP_UTF8, 0, s, -1, w, n);
    return w;
}

static void say(const char *text) { fprintf(stdout, "Nebulist window: %s\n", text); fflush(stdout); }

static void fitToWindow(void) {
    if (!controller) return;
    RECT r;
    GetClientRect(window, &r);
    ICoreWebView2Controller_put_Bounds(controller, r);
}

// ---- the controller is ready: set it up and show the interface

static HRESULT STDMETHODCALLTYPE ctlQuery(ICoreWebView2CreateCoreWebView2ControllerCompletedHandler *self, REFIID riid, void **out) {
    (void)riid; *out = self; return S_OK;
}
static ULONG STDMETHODCALLTYPE ctlAddRef(ICoreWebView2CreateCoreWebView2ControllerCompletedHandler *self) { (void)self; return 1; }
static ULONG STDMETHODCALLTYPE ctlRelease(ICoreWebView2CreateCoreWebView2ControllerCompletedHandler *self) { (void)self; return 1; }
static HRESULT STDMETHODCALLTYPE ctlInvoke(ICoreWebView2CreateCoreWebView2ControllerCompletedHandler *self, HRESULT result,
                                           ICoreWebView2Controller *created) {
    (void)self;
    if (FAILED(result) || !created) {
        failure = FAILED(result) ? result : E_FAIL;
        say("could not create the view");
        PostMessageW(window, WM_CLOSE, 0, 0);
        return S_OK;
    }
    controller = created;
    ICoreWebView2Controller_AddRef(controller);
    ICoreWebView2Controller_get_CoreWebView2(controller, &webview);
    ICoreWebView2Settings *settings = NULL;
    if (SUCCEEDED(ICoreWebView2_get_Settings(webview, &settings)) && settings) {
        ICoreWebView2Settings_put_IsStatusBarEnabled(settings, FALSE);
        ICoreWebView2Settings_put_AreDefaultContextMenusEnabled(settings, FALSE);
        ICoreWebView2Settings_put_IsZoomControlEnabled(settings, FALSE);   // Ctrl + scroll zooms the image
        ICoreWebView2Settings_put_AreDevToolsEnabled(settings, FALSE);
        ICoreWebView2Settings_Release(settings);
    }
    fitToWindow();
    ICoreWebView2_Navigate(webview, startURL);
    say("ready");
    return S_OK;
}
static ICoreWebView2CreateCoreWebView2ControllerCompletedHandlerVtbl ctlVtbl = { ctlQuery, ctlAddRef, ctlRelease, ctlInvoke };
static ICoreWebView2CreateCoreWebView2ControllerCompletedHandler ctlHandler = { &ctlVtbl };

// ---- the environment is ready: make the view in the window

static HRESULT STDMETHODCALLTYPE envQuery(ICoreWebView2CreateCoreWebView2EnvironmentCompletedHandler *self, REFIID riid, void **out) {
    (void)riid; *out = self; return S_OK;
}
static ULONG STDMETHODCALLTYPE envAddRef(ICoreWebView2CreateCoreWebView2EnvironmentCompletedHandler *self) { (void)self; return 1; }
static ULONG STDMETHODCALLTYPE envRelease(ICoreWebView2CreateCoreWebView2EnvironmentCompletedHandler *self) { (void)self; return 1; }
static HRESULT STDMETHODCALLTYPE envInvoke(ICoreWebView2CreateCoreWebView2EnvironmentCompletedHandler *self, HRESULT result,
                                           ICoreWebView2Environment *env) {
    (void)self;
    if (FAILED(result) || !env) {
        failure = FAILED(result) ? result : E_FAIL;
        say("WebView2 could not start");
        PostMessageW(window, WM_CLOSE, 0, 0);
        return S_OK;
    }
    HRESULT hr = ICoreWebView2Environment_CreateCoreWebView2Controller(env, window, &ctlHandler);
    if (FAILED(hr)) { failure = hr; PostMessageW(window, WM_CLOSE, 0, 0); }
    return S_OK;
}
static ICoreWebView2CreateCoreWebView2EnvironmentCompletedHandlerVtbl envVtbl = { envQuery, envAddRef, envRelease, envInvoke };
static ICoreWebView2CreateCoreWebView2EnvironmentCompletedHandler envHandler = { &envVtbl };

// ---- the window

static LRESULT CALLBACK windowProc(HWND hwnd, UINT msg, WPARAM wp, LPARAM lp) {
    switch (msg) {
    case WM_SIZE:
        fitToWindow();
        return 0;
    case WM_GETMINMAXINFO: {
        MINMAXINFO *m = (MINMAXINFO *)lp;
        UINT dpi = GetDpiForWindow(hwnd);
        m->ptMinTrackSize.x = MulDiv(900, (int)dpi, 96);
        m->ptMinTrackSize.y = MulDiv(600, (int)dpi, 96);
        return 0;
    }
    case WM_DPICHANGED: {
        RECT *r = (RECT *)lp;
        SetWindowPos(hwnd, NULL, r->left, r->top, r->right - r->left, r->bottom - r->top, SWP_NOZORDER | SWP_NOACTIVATE);
        return 0;
    }
    case WM_ERASEBKGND: {
        RECT r; GetClientRect(hwnd, &r);
        HBRUSH b = CreateSolidBrush(RGB(0x1E, 0x1E, 0x1E));
        FillRect((HDC)wp, &r, b);
        DeleteObject(b);
        return 1;
    }
    case WM_DESTROY:
        if (controller) { ICoreWebView2Controller_Close(controller); ICoreWebView2Controller_Release(controller); controller = NULL; }
        PostQuitMessage(0);
        return 0;
    }
    return DefWindowProcW(hwnd, msg, wp, lp);
}

/// The title bar in the app's colours (Windows 11; Windows 10 gets the dark title bar).
static void darkTitleBar(HWND hwnd) {
    BOOL dark = TRUE;
    DwmSetWindowAttribute(hwnd, 20 /* DWMWA_USE_IMMERSIVE_DARK_MODE */, &dark, sizeof dark);
    COLORREF caption = RGB(0x35, 0x35, 0x35), text = RGB(0xE8, 0xE8, 0xE8), border = RGB(0x1B, 0x1B, 0x1B);
    DwmSetWindowAttribute(hwnd, 35 /* DWMWA_CAPTION_COLOR */, &caption, sizeof caption);
    DwmSetWindowAttribute(hwnd, 36 /* DWMWA_TEXT_COLOR */, &text, sizeof text);
    DwmSetWindowAttribute(hwnd, 34 /* DWMWA_BORDER_COLOR */, &border, sizeof border);
}

int nebulist_window_run(const char *url, const char *dataFolder, const char *title) {
    // WebView2 present? (it is part of Windows 11 and of every updated Windows 10)
    LPWSTR version = NULL;
    if (FAILED(GetAvailableCoreWebView2BrowserVersionString(NULL, &version)) || !version) {
        say("WebView2 is not installed");
        return -1;
    }
    char v[64] = {0};
    WideCharToMultiByte(CP_UTF8, 0, version, -1, v, (int)sizeof v - 1, NULL, NULL);
    CoTaskMemFree(version);
    fprintf(stdout, "Nebulist window: WebView2 %s\n", v); fflush(stdout);

    SetProcessDpiAwarenessContext(DPI_AWARENESS_CONTEXT_PER_MONITOR_AWARE_V2);
    CoInitializeEx(NULL, COINIT_APARTMENTTHREADED);
    // no white flash before the interface has drawn
    SetEnvironmentVariableW(L"WEBVIEW2_DEFAULT_BACKGROUND_COLOR", L"FF1E1E1E");

    HINSTANCE inst = GetModuleHandleW(NULL);
    WNDCLASSEXW wc = { sizeof wc };
    wc.lpfnWndProc = windowProc;
    wc.hInstance = inst;
    wc.hCursor = LoadCursorW(NULL, (LPCWSTR)IDC_ARROW);
    wc.hIcon = LoadIconW(inst, MAKEINTRESOURCEW(1));
    if (!wc.hIcon) wc.hIcon = LoadIconW(NULL, (LPCWSTR)IDI_APPLICATION);
    wc.hIconSm = wc.hIcon;
    wc.lpszClassName = L"NebulistWindow";
    RegisterClassExW(&wc);

    wchar_t *wtitle = wide(title);
    // 1500 × 950 at 100 %, scaled for the screen, centred, never larger than the work area
    UINT dpi = GetDpiForSystem();
    int w = MulDiv(1500, (int)dpi, 96), h = MulDiv(950, (int)dpi, 96);
    RECT work; SystemParametersInfoW(SPI_GETWORKAREA, 0, &work, 0);
    if (w > work.right - work.left) w = work.right - work.left;
    if (h > work.bottom - work.top) h = work.bottom - work.top;
    int x = work.left + ((work.right - work.left) - w) / 2, y = work.top + ((work.bottom - work.top) - h) / 2;
    window = CreateWindowExW(0, wc.lpszClassName, wtitle, WS_OVERLAPPEDWINDOW, x, y, w, h, NULL, NULL, inst, NULL);
    if (!window) { say("could not create the window"); return -2; }
    darkTitleBar(window);
    ShowWindow(window, SW_SHOWNORMAL);
    UpdateWindow(window);

    startURL = wide(url);
    wchar_t *wdata = wide(dataFolder);
    HRESULT hr = CreateCoreWebView2EnvironmentWithOptions(NULL, wdata, NULL, &envHandler);
    if (FAILED(hr)) {
        say("WebView2 could not start");
        DestroyWindow(window);
        return -3;
    }

    MSG msg;
    while (GetMessageW(&msg, NULL, 0, 0) > 0) {
        TranslateMessage(&msg);
        DispatchMessageW(&msg);
    }
    CoUninitialize();
    if (FAILED(failure)) return controller ? (int)failure : -4;
    return 0;
}

#else

int nebulist_window_run(const char *url, const char *dataFolder, const char *title) {
    (void)url; (void)dataFolder; (void)title;
    return -1;   // only on Windows; elsewhere the app opens in the browser
}

#endif
