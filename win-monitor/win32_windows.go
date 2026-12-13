//go:build windows

package main

import (
	"fmt"
	"runtime"
	"strings"
	"sync"
	"syscall"
	"time"
	"unsafe"
)

var (
	user32   = syscall.NewLazyDLL("user32.dll")
	gdi32    = syscall.NewLazyDLL("gdi32.dll")
	kernel32 = syscall.NewLazyDLL("kernel32.dll")

	procSetProcessDPIAware   = user32.NewProc("SetProcessDPIAware")
	procRegisterClassExW     = user32.NewProc("RegisterClassExW")
	procCreateWindowExW      = user32.NewProc("CreateWindowExW")
	procDefWindowProcW       = user32.NewProc("DefWindowProcW")
	procShowWindow           = user32.NewProc("ShowWindow")
	procUpdateWindow         = user32.NewProc("UpdateWindow")
	procDestroyWindow        = user32.NewProc("DestroyWindow")
	procGetMessageW          = user32.NewProc("GetMessageW")
	procTranslateMessage     = user32.NewProc("TranslateMessage")
	procDispatchMessageW     = user32.NewProc("DispatchMessageW")
	procPostMessageW         = user32.NewProc("PostMessageW")
	procPostQuitMessage      = user32.NewProc("PostQuitMessage")
	procSendMessageW         = user32.NewProc("SendMessageW")
	procLoadCursorW          = user32.NewProc("LoadCursorW")
	procShowCursor           = user32.NewProc("ShowCursor")
	procGetSystemMetrics     = user32.NewProc("GetSystemMetrics")
	procGetClientRect        = user32.NewProc("GetClientRect")
	procSetWindowLongPtrW    = user32.NewProc("SetWindowLongPtrW")
	procSetWindowPos         = user32.NewProc("SetWindowPos")
	procBeginPaint           = user32.NewProc("BeginPaint")
	procEndPaint             = user32.NewProc("EndPaint")
	procInvalidateRect       = user32.NewProc("InvalidateRect")
	procSetWindowTextW       = user32.NewProc("SetWindowTextW")
	procGetWindowTextW       = user32.NewProc("GetWindowTextW")
	procGetWindowTextLengthW = user32.NewProc("GetWindowTextLengthW")
	procEnableWindow         = user32.NewProc("EnableWindow")
	procSetFocus             = user32.NewProc("SetFocus")
	procSetForegroundWindow  = user32.NewProc("SetForegroundWindow")
	procSetTimer             = user32.NewProc("SetTimer")
	procKillTimer            = user32.NewProc("KillTimer")
	procFillRect             = user32.NewProc("FillRect")

	procGetStockObject    = gdi32.NewProc("GetStockObject")
	procCreateFontW       = gdi32.NewProc("CreateFontW")
	procDeleteObject      = gdi32.NewProc("DeleteObject")
	procSetStretchBltMode = gdi32.NewProc("SetStretchBltMode")
	procStretchDIBits     = gdi32.NewProc("StretchDIBits")
	procSetDIBitsToDevice = gdi32.NewProc("SetDIBitsToDevice")

	procGetModuleHandleW        = kernel32.NewProc("GetModuleHandleW")
	procSetThreadExecutionState = kernel32.NewProc("SetThreadExecutionState")
)

const (
	WS_OVERLAPPED       = 0x00000000
	WS_POPUP            = 0x80000000
	WS_CHILD            = 0x40000000
	WS_MINIMIZEBOX      = 0x00020000
	WS_MAXIMIZEBOX      = 0x00010000
	WS_VISIBLE          = 0x10000000
	WS_CAPTION          = 0x00C00000
	WS_BORDER           = 0x00800000
	WS_SYSMENU          = 0x00080000
	WS_THICKFRAME       = 0x00040000
	WS_TABSTOP          = 0x00010000
	WS_OVERLAPPEDWINDOW = WS_OVERLAPPED | WS_CAPTION | WS_SYSMENU | WS_THICKFRAME | WS_MINIMIZEBOX | WS_MAXIMIZEBOX

	WS_EX_CLIENTEDGE = 0x00000200

	ES_AUTOHSCROLL = 0x0080

	BS_PUSHBUTTON    = 0x00000000
	BS_DEFPUSHBUTTON = 0x00000001

	CS_HREDRAW = 0x0002
	CS_VREDRAW = 0x0001

	SW_HIDE = 0
	SW_SHOW = 5

	SM_CXSCREEN = 0
	SM_CYSCREEN = 1

	IDC_ARROW = 32512

	COLOR_BTNFACE = 15
	BLACK_BRUSH   = 4

	GWL_STYLE = ^uintptr(15) // -16

	HWND_TOP       = 0
	SWP_FRAMECHANGED = 0x0020
	SWP_SHOWWINDOW   = 0x0040

	WM_DESTROY     = 0x0002
	WM_CLOSE       = 0x0010
	WM_PAINT       = 0x000F
	WM_ERASEBKGND  = 0x0014
	WM_SETFONT     = 0x0030
	WM_KEYDOWN     = 0x0100
	WM_COMMAND     = 0x0111
	WM_TIMER       = 0x0113
	WM_MOUSEMOVE   = 0x0200

	WM_APP              = 0x8000
	WM_APP_NEWFRAME     = WM_APP + 1
	WM_APP_CONNECTED    = WM_APP + 2
	WM_APP_CONNECT_FAIL = WM_APP + 3
	WM_APP_DISCONNECTED = WM_APP + 4

	VK_ESCAPE = 0x1B
	VK_RETURN = 0x0D
	VK_F11    = 0x7A

	BI_RGB         = 0
	DIB_RGB_COLORS = 0
	SRCCOPY        = 0x00CC0020
	COLORONCOLOR   = 3

	ES_CONTINUOUS       = 0x80000000
	ES_SYSTEM_REQUIRED  = 0x00000001
	ES_DISPLAY_REQUIRED = 0x00000002

	ID_STATUS_LABEL = 101
	ID_IP_EDIT      = 102
	ID_BTN_CONNECT  = 103
	ID_BTN_DISCOVER = 104

	TIMER_HIDE_CURSOR = 1
)

type point struct {
	X, Y int32
}

type rect struct {
	Left, Top, Right, Bottom int32
}

type wndClassExW struct {
	CbSize        uint32
	Style         uint32
	LpfnWndProc   uintptr
	CbClsExtra    int32
	CbWndExtra    int32
	HInstance     uintptr
	HIcon         uintptr
	HCursor       uintptr
	HbrBackground uintptr
	LpszMenuName  *uint16
	LpszClassName *uint16
	HIconSm       uintptr
}

type msg struct {
	Hwnd    uintptr
	Message uint32
	WParam  uintptr
	LParam  uintptr
	Time    uint32
	Pt      point
}

type paintStruct struct {
	Hdc         uintptr
	FErase      int32
	RcPaint     rect
	FRestore    int32
	FIncUpdate  int32
	RgbReserved [32]byte
}

type bitmapInfoHeader struct {
	BiSize          uint32
	BiWidth         int32
	BiHeight        int32
	BiPlanes        uint16
	BiBitCount      uint16
	BiCompression   uint32
	BiSizeImage     uint32
	BiXPelsPerMeter int32
	BiYPelsPerMeter int32
	BiClrUsed       uint32
	BiClrImportant  uint32
}

type bitmapInfo struct {
	BmiHeader bitmapInfoHeader
	BmiColors [1]uint32
}

type monitorApp struct {
	hInstance    uintptr
	uiFont       uintptr
	monitorHwnd  uintptr
	settingsHwnd uintptr
	statusHwnd   uintptr
	ipEditHwnd   uintptr
	btnConnHwnd  uintptr
	btnDiscHwnd  uintptr

	fullscreen   bool
	cursorHidden bool
	connecting   bool

	frameMu      sync.Mutex
	currentFrame DecodedFrame
	hasFrame     bool

	statusMu    sync.Mutex
	pendingMsg  string
	pendingAddr string

	clientMu sync.Mutex
	client   *StreamClient
}

var appInstance *monitorApp

func utf16Ptr(s string) *uint16 {
	p, _ := syscall.UTF16PtrFromString(s)
	return p
}

func runApp(cliHost string) {
	runtime.LockOSThread()
	defer runtime.UnlockOSThread()

	procSetProcessDPIAware.Call()

	hInst, _, _ := procGetModuleHandleW.Call(0)
	app := &monitorApp{
		hInstance:  hInst,
		fullscreen: true,
	}
	appInstance = app

	if err := app.createWindows(); err != nil {
		return
	}
	defer func() {
		if app.uiFont != 0 {
			procDeleteObject.Call(app.uiFont)
		}
		app.allowSleep()
		app.stopStream()
	}()

	lastHost := LoadLastHost()
	if cliHost != "" {
		lastHost = NormalizeAddress(cliHost)
	}
	if lastHost != "" {
		app.setEditText(lastHost)
	}

	// Start auto-connect immediately on launch (without showing settings window unless it fails)
	if cliHost != "" {
		app.startConnectDirect(cliHost)
	} else {
		app.startAutoDiscoverAndConnect(lastHost)
	}

	var m msg
	for {
		ret, _, _ := procGetMessageW.Call(uintptr(unsafe.Pointer(&m)), 0, 0, 0)
		if int32(ret) <= 0 {
			break
		}
		procTranslateMessage.Call(uintptr(unsafe.Pointer(&m)))
		procDispatchMessageW.Call(uintptr(unsafe.Pointer(&m)))
	}
}

func (a *monitorApp) createWindows() error {
	arrowCursor, _, _ := procLoadCursorW.Call(0, IDC_ARROW)
	blackBrush, _, _ := procGetStockObject.Call(BLACK_BRUSH)

	// 1. Register & create Monitor window
	monClass := utf16Ptr("HPMonitorDisplayClass")
	wcMon := wndClassExW{
		CbSize:        uint32(unsafe.Sizeof(wndClassExW{})),
		Style:         CS_HREDRAW | CS_VREDRAW,
		LpfnWndProc:   syscall.NewCallback(monitorWndProc),
		HInstance:     a.hInstance,
		HCursor:       arrowCursor,
		HbrBackground: blackBrush,
		LpszClassName: monClass,
	}
	procRegisterClassExW.Call(uintptr(unsafe.Pointer(&wcMon)))

	screenW, _, _ := procGetSystemMetrics.Call(SM_CXSCREEN)
	screenH, _, _ := procGetSystemMetrics.Call(SM_CYSCREEN)

	a.monitorHwnd, _, _ = procCreateWindowExW.Call(
		0,
		uintptr(unsafe.Pointer(monClass)),
		uintptr(unsafe.Pointer(utf16Ptr("HP Monitor"))),
		WS_POPUP,
		0, 0, screenW, screenH,
		0, 0, a.hInstance, 0,
	)
	if a.monitorHwnd == 0 {
		return fmt.Errorf("monitor oynasi yaratilmadi")
	}

	// 2. Register & create Settings window
	setClass := utf16Ptr("HPMonitorSettingsClass")
	wcSet := wndClassExW{
		CbSize:        uint32(unsafe.Sizeof(wndClassExW{})),
		Style:         CS_HREDRAW | CS_VREDRAW,
		LpfnWndProc:   syscall.NewCallback(settingsWndProc),
		HInstance:     a.hInstance,
		HCursor:       arrowCursor,
		HbrBackground: uintptr(COLOR_BTNFACE + 1),
		LpszClassName: setClass,
	}
	procRegisterClassExW.Call(uintptr(unsafe.Pointer(&wcSet)))

	winW := uintptr(470)
	winH := uintptr(245)
	posX := (screenW - winW) / 2
	posY := (screenH - winH) / 2

	a.settingsHwnd, _, _ = procCreateWindowExW.Call(
		0,
		uintptr(unsafe.Pointer(setClass)),
		uintptr(unsafe.Pointer(utf16Ptr("HP Monitor — MacBook ga ulanish"))),
		WS_OVERLAPPED|WS_CAPTION|WS_SYSMENU|WS_MINIMIZEBOX,
		posX, posY, winW, winH,
		0, 0, a.hInstance, 0,
	)
	if a.settingsHwnd == 0 {
		return fmt.Errorf("sozlash oynasi yaratilmadi")
	}

	a.uiFont, _, _ = procCreateFontW.Call(
		^uintptr(14), // -15px
		0, 0, 0,
		400, // FW_NORMAL
		0, 0, 0,
		1, // DEFAULT_CHARSET
		0, 0, 0, 0,
		uintptr(unsafe.Pointer(utf16Ptr("Segoe UI"))),
	)

	a.createSettingsControls()
	return nil
}

func (a *monitorApp) createSettingsControls() {
	createCtrl := func(className, text string, exStyle, style uintptr, x, y, w, h, id uintptr) uintptr {
		hwnd, _, _ := procCreateWindowExW.Call(
			exStyle,
			uintptr(unsafe.Pointer(utf16Ptr(className))),
			uintptr(unsafe.Pointer(utf16Ptr(text))),
			WS_CHILD|WS_VISIBLE|style,
			x, y, w, h,
			a.settingsHwnd, id, a.hInstance, 0,
		)
		if hwnd != 0 && a.uiFont != 0 {
			procSendMessageW.Call(hwnd, WM_SETFONT, a.uiFont, 1)
		}
		return hwnd
	}

	a.statusHwnd = createCtrl(
		"STATIC",
		"MacBook qidirilmoqda...",
		0, 0,
		20, 16, 415, 42, ID_STATUS_LABEL,
	)

	createCtrl(
		"STATIC",
		"MacBook IP manzili (masalan: 192.168.1.15):",
		0, 0,
		20, 68, 415, 20, 0,
	)

	a.ipEditHwnd = createCtrl(
		"EDIT",
		"",
		WS_EX_CLIENTEDGE, ES_AUTOHSCROLL|WS_TABSTOP,
		20, 92, 415, 28, ID_IP_EDIT,
	)

	a.btnConnHwnd = createCtrl(
		"BUTTON",
		"Ulanish",
		0, BS_DEFPUSHBUTTON|WS_TABSTOP,
		20, 134, 200, 34, ID_BTN_CONNECT,
	)

	a.btnDiscHwnd = createCtrl(
		"BUTTON",
		"Avto-qidirish",
		0, BS_PUSHBUTTON|WS_TABSTOP,
		235, 134, 200, 34, ID_BTN_DISCOVER,
	)

	createCtrl(
		"STATIC",
		"Monitor rejimi: F11 (Fullscreen/Oyna)  |  Esc (Sozlamalar)  |  Alt+F4 (Chiqish)",
		0, 0,
		20, 182, 420, 20, 0,
	)
}

func (a *monitorApp) setStatusText(text string) {
	if a.statusHwnd != 0 {
		procSetWindowTextW.Call(a.statusHwnd, uintptr(unsafe.Pointer(utf16Ptr(text))))
	}
}

func (a *monitorApp) setEditText(text string) {
	if a.ipEditHwnd != 0 {
		procSetWindowTextW.Call(a.ipEditHwnd, uintptr(unsafe.Pointer(utf16Ptr(text))))
	}
}

func (a *monitorApp) getEditText() string {
	if a.ipEditHwnd == 0 {
		return ""
	}
	length, _, _ := procGetWindowTextLengthW.Call(a.ipEditHwnd)
	if length == 0 {
		return ""
	}
	buf := make([]uint16, length+1)
	procGetWindowTextW.Call(a.ipEditHwnd, uintptr(unsafe.Pointer(&buf[0])), length+1)
	return strings.TrimSpace(syscall.UTF16ToString(buf))
}

func (a *monitorApp) setButtonsEnabled(enabled bool) {
	val := uintptr(0)
	if enabled {
		val = 1
	}
	procEnableWindow.Call(a.btnConnHwnd, val)
	procEnableWindow.Call(a.btnDiscHwnd, val)
	procEnableWindow.Call(a.ipEditHwnd, val)
}

func (a *monitorApp) keepAwake() {
	procSetThreadExecutionState.Call(ES_CONTINUOUS | ES_DISPLAY_REQUIRED | ES_SYSTEM_REQUIRED)
}

func (a *monitorApp) allowSleep() {
	procSetThreadExecutionState.Call(ES_CONTINUOUS)
}

func (a *monitorApp) showCursor(show bool) {
	if show && a.cursorHidden {
		procShowCursor.Call(1)
		a.cursorHidden = false
	} else if !show && !a.cursorHidden {
		procShowCursor.Call(0)
		a.cursorHidden = true
	}
}

func (a *monitorApp) stopStream() {
	a.clientMu.Lock()
	c := a.client
	a.client = nil
	a.clientMu.Unlock()
	if c != nil {
		c.Close()
	}
}

func (a *monitorApp) enterMonitorMode() {
	a.keepAwake()
	procShowWindow.Call(a.settingsHwnd, SW_HIDE)

	a.fullscreen = true
	a.applyMonitorWindowStyle()
	procShowWindow.Call(a.monitorHwnd, SW_SHOW)
	procSetForegroundWindow.Call(a.monitorHwnd)
	procSetFocus.Call(a.monitorHwnd)
	procSetTimer.Call(a.monitorHwnd, TIMER_HIDE_CURSOR, 2500, 0)
}

func (a *monitorApp) applyMonitorWindowStyle() {
	screenW, _, _ := procGetSystemMetrics.Call(SM_CXSCREEN)
	screenH, _, _ := procGetSystemMetrics.Call(SM_CYSCREEN)

	if a.fullscreen {
		procSetWindowLongPtrW.Call(a.monitorHwnd, GWL_STYLE, WS_POPUP|WS_VISIBLE)
		procSetWindowPos.Call(
			a.monitorHwnd, HWND_TOP,
			0, 0, screenW, screenH,
			SWP_FRAMECHANGED|SWP_SHOWWINDOW,
		)
	} else {
		a.showCursor(true)
		procKillTimer.Call(a.monitorHwnd, TIMER_HIDE_CURSOR)
		w := uintptr(1280)
		h := uintptr(720)
		if screenW < w {
			w = screenW * 8 / 10
		}
		if screenH < h {
			h = screenH * 8 / 10
		}
		x := (screenW - w) / 2
		y := (screenH - h) / 2
		procSetWindowLongPtrW.Call(a.monitorHwnd, GWL_STYLE, WS_OVERLAPPEDWINDOW|WS_VISIBLE)
		procSetWindowPos.Call(
			a.monitorHwnd, HWND_TOP,
			x, y, w, h,
			SWP_FRAMECHANGED|SWP_SHOWWINDOW,
		)
	}
}

func (a *monitorApp) showSettingsMode(message string) {
	a.allowSleep()
	a.showCursor(true)
	procKillTimer.Call(a.monitorHwnd, TIMER_HIDE_CURSOR)
	procShowWindow.Call(a.monitorHwnd, SW_HIDE)

	if message != "" {
		a.setStatusText(message)
	}
	a.setButtonsEnabled(true)
	procShowWindow.Call(a.settingsHwnd, SW_SHOW)
	procSetForegroundWindow.Call(a.settingsHwnd)
	procSetFocus.Call(a.ipEditHwnd)
}

func (a *monitorApp) startAutoDiscoverAndConnect(lastSaved string) {
	if a.connecting {
		return
	}
	a.connecting = true
	a.setButtonsEnabled(false)
	a.setStatusText("Tarmoqda MacBook qidirilmoqda...")

	go func() {
		addr, _, err := FindServerAddress(lastSaved, 3200*time.Millisecond)
		if err != nil {
			a.notifyConnectFail("MacBook topilmadi. MacBook'da mac-sender ishga tushirilganini tekshiring yoki IP kiriting.")
			return
		}
		a.connectToAddress(addr)
	}()
}

func (a *monitorApp) startConnectDirect(addr string) {
	if a.connecting {
		return
	}
	norm := NormalizeAddress(addr)
	if norm == "" {
		a.showSettingsMode("Iltimos, MacBook IP manzilini kiriting.")
		return
	}
	a.connecting = true
	a.setButtonsEnabled(false)
	a.setStatusText(fmt.Sprintf("%s ga ulanilmoqda...", norm))

	go func() {
		a.connectToAddress(norm)
	}()
}

func (a *monitorApp) connectToAddress(addr string) {
	a.stopStream()

	client, err := ConnectStream(
		addr,
		func(frame DecodedFrame) {
			a.frameMu.Lock()
			a.currentFrame = frame
			a.hasFrame = true
			a.frameMu.Unlock()
			procPostMessageW.Call(a.monitorHwnd, WM_APP_NEWFRAME, 0, 0)
		},
		func(err error) {
			a.statusMu.Lock()
			a.pendingMsg = "MacBook bilan aloqa uzildi. Qayta ulanish uchun tugmani bosing."
			a.statusMu.Unlock()
			procPostMessageW.Call(a.settingsHwnd, WM_APP_DISCONNECTED, 0, 0)
		},
	)
	if err != nil {
		a.notifyConnectFail(fmt.Sprintf("%s ga ulanib bo'lmadi: %v", addr, err))
		return
	}

	SaveLastHost(addr)

	a.clientMu.Lock()
	a.client = client
	a.clientMu.Unlock()

	a.statusMu.Lock()
	a.pendingAddr = addr
	a.statusMu.Unlock()
	procPostMessageW.Call(a.settingsHwnd, WM_APP_CONNECTED, 0, 0)
}

func (a *monitorApp) notifyConnectFail(msg string) {
	a.statusMu.Lock()
	a.pendingMsg = msg
	a.statusMu.Unlock()
	procPostMessageW.Call(a.settingsHwnd, WM_APP_CONNECT_FAIL, 0, 0)
}

func (a *monitorApp) paintMonitor(hwnd uintptr) {
	var ps paintStruct
	hdc, _, _ := procBeginPaint.Call(hwnd, uintptr(unsafe.Pointer(&ps)))
	defer procEndPaint.Call(hwnd, uintptr(unsafe.Pointer(&ps)))

	var rc rect
	procGetClientRect.Call(hwnd, uintptr(unsafe.Pointer(&rc)))
	winW := rc.Right - rc.Left
	winH := rc.Bottom - rc.Top
	if winW <= 0 || winH <= 0 {
		return
	}

	a.frameMu.Lock()
	defer a.frameMu.Unlock()

	if !a.hasFrame || len(a.currentFrame.BGRA) == 0 {
		blackBrush, _, _ := procGetStockObject.Call(BLACK_BRUSH)
		procFillRect.Call(hdc, uintptr(unsafe.Pointer(&rc)), blackBrush)
		return
	}

	fw := int32(a.currentFrame.Width)
	fh := int32(a.currentFrame.Height)

	bmi := bitmapInfo{
		BmiHeader: bitmapInfoHeader{
			BiSize:        uint32(unsafe.Sizeof(bitmapInfoHeader{})),
			BiWidth:       fw,
			BiHeight:      -fh, // Top-down DIB
			BiPlanes:      1,
			BiBitCount:    32,
			BiCompression: BI_RGB,
		},
	}

	pixPtr := uintptr(unsafe.Pointer(&a.currentFrame.BGRA[0]))
	bmiPtr := uintptr(unsafe.Pointer(&bmi))

	if fw == winW && fh == winH {
		procSetDIBitsToDevice.Call(
			hdc,
			0, 0, uintptr(fw), uintptr(fh),
			0, 0, 0, uintptr(fh),
			pixPtr, bmiPtr, DIB_RGB_COLORS,
		)
	} else {
		procSetStretchBltMode.Call(hdc, COLORONCOLOR)
		procStretchDIBits.Call(
			hdc,
			0, 0, uintptr(winW), uintptr(winH),
			0, 0, uintptr(fw), uintptr(fh),
			pixPtr, bmiPtr, DIB_RGB_COLORS, SRCCOPY,
		)
	}
}

func monitorWndProc(hwnd uintptr, umsg uint32, wParam, lParam uintptr) uintptr {
	app := appInstance
	if app == nil {
		r, _, _ := procDefWindowProcW.Call(hwnd, uintptr(umsg), wParam, lParam)
		return r
	}

	switch umsg {
	case WM_ERASEBKGND:
		return 1

	case WM_APP_NEWFRAME:
		procInvalidateRect.Call(hwnd, 0, 0)
		procUpdateWindow.Call(hwnd)
		return 0

	case WM_PAINT:
		app.paintMonitor(hwnd)
		return 0

	case WM_MOUSEMOVE:
		if app.fullscreen {
			app.showCursor(true)
			procSetTimer.Call(hwnd, TIMER_HIDE_CURSOR, 2500, 0)
		}
		return 0

	case WM_TIMER:
		if wParam == TIMER_HIDE_CURSOR && app.fullscreen {
			procKillTimer.Call(hwnd, TIMER_HIDE_CURSOR)
			app.showCursor(false)
		}
		return 0

	case WM_KEYDOWN:
		switch wParam {
		case VK_F11:
			app.fullscreen = !app.fullscreen
			app.applyMonitorWindowStyle()
			return 0
		case VK_ESCAPE:
			app.stopStream()
			app.showSettingsMode("Monitor rejimi to'xtatildi. Qayta ulanish uchun tugmani bosing.")
			return 0
		}

	case WM_CLOSE:
		app.stopStream()
		procDestroyWindow.Call(app.monitorHwnd)
		procDestroyWindow.Call(app.settingsHwnd)
		procPostQuitMessage.Call(0)
		return 0
	}

	r, _, _ := procDefWindowProcW.Call(hwnd, uintptr(umsg), wParam, lParam)
	return r
}

func settingsWndProc(hwnd uintptr, umsg uint32, wParam, lParam uintptr) uintptr {
	app := appInstance
	if app == nil {
		r, _, _ := procDefWindowProcW.Call(hwnd, uintptr(umsg), wParam, lParam)
		return r
	}

	switch umsg {
	case WM_APP_CONNECTED:
		app.connecting = false
		app.statusMu.Lock()
		addr := app.pendingAddr
		app.statusMu.Unlock()
		if addr != "" {
			app.setEditText(addr)
		}
		app.enterMonitorMode()
		return 0

	case WM_APP_CONNECT_FAIL:
		app.connecting = false
		app.statusMu.Lock()
		text := app.pendingMsg
		app.statusMu.Unlock()
		app.showSettingsMode(text)
		return 0

	case WM_APP_DISCONNECTED:
		app.connecting = false
		app.stopStream()
		app.statusMu.Lock()
		text := app.pendingMsg
		app.statusMu.Unlock()
		app.showSettingsMode(text)
		return 0

	case WM_COMMAND:
		ctrlID := wParam & 0xFFFF
		switch ctrlID {
		case ID_BTN_CONNECT:
			addr := app.getEditText()
			app.startConnectDirect(addr)
			return 0
		case ID_BTN_DISCOVER:
			app.startAutoDiscoverAndConnect("")
			return 0
		}

	case WM_KEYDOWN:
		if wParam == VK_RETURN {
			addr := app.getEditText()
			app.startConnectDirect(addr)
			return 0
		}

	case WM_CLOSE:
		app.stopStream()
		procDestroyWindow.Call(app.monitorHwnd)
		procDestroyWindow.Call(app.settingsHwnd)
		procPostQuitMessage.Call(0)
		return 0

	case WM_DESTROY:
		procPostQuitMessage.Call(0)
		return 0
	}

	r, _, _ := procDefWindowProcW.Call(hwnd, uintptr(umsg), wParam, lParam)
	return r
}
