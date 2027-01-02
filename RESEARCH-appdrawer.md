# App Drawer 研究筆記（2027-01-01 夜）

## 學到的事

1. **字母清單不是 Spotlight**：App Library 搜尋欄 editing（tap search 或下滑）才出現字母清單＋右側字母索引。
   https://macmost.com/how-to-use-the-ios-14-app-library.html
2. **原版 present 路徑在 SBIconController**（iOS 17 header 證據）：
   `presentLibraryForIconManager:windowScene:animated:`，無 block；
   scene 用同物件 `mainDisplayWindowScene` property；
   另有 `dismissLibraryForIconManager:windowScene:animated:`、
   `presentLibraryFromOverlayControllerAnimated:completion:`（block）。
   https://headers.alexandra.lu/ios/17.0/header/System/Library/PrivateFrameworks/SpringBoard.framework/SpringBoard/SBIconController.h
3. **v28 走錯路**：overscroll `canPresent=0`，setVisible/_updateOverscroll 不會自己 present。
4. **pan 60Hz 是 UIKit 正常**：觸控約 60Hz 交付，多出來的 coalesced；
   snap 交系統（CAAnimation/UIKit pacing）才有機會 120。
   https://apple-docs.everest.mt/docs/uikit/getting-high-fidelity-input-with-coalesced-touches/
   https://developer.apple.com/documentation/quartzcore/optimizing-iphone-and-ipad-apps-to-support-promotion-displays
5. **卡中間根因**：`.failed` 不呼叫 action（只有 cancelled 最後呼叫一次），
   handler 裡寫 failed 清理是死碼；要 watchdog 強制 settle。
   https://apple-docs.everest.mt/docs/uikit/about-the-gesture-recognizer-state-machine/
6. **方向判斷太晚會卡死等它失敗的 scroll view**（約 10pt 後 fail 不被接受）。
   https://github.com/software-mansion/react-native-gesture-handler/issues/4738
7. **JSExport struct 黑名單**：只支援 CGPoint/NSRange/CGRect/CGSize；
   CAFrameRateRange/UIEdgeInsets/CGAffineTransform 不支援；
   JS function 轉 block 只限 void 回傳＋支援型別；
   delegate 回 BOOL 不能用 JS function 頂。
   https://docs.rs/objc2-javascript-core/latest/objc2_javascript_core/trait.JSExport.html
8. **timer/displaylink 要註冊 common modes**，tracking 期間 default mode 停擺。
   https://apple-docs.everest.mt/docs/wwdc/wwdc2012-223/

## v29 修法
- Dock 上滑 → `presentLibraryForIconManager:windowScene:animated:`（首選），
  失敗才走 v28 overscroll fallback；3 tick 後 beginEditingForSearchField 進字母清單。
- watchdog：dragging 超過 600ms 且 recognizer 不在 began/changed → 強制 settle。
- protocol bump 29 系列；signals v:29、stockStep=present-library。

## 未證實
- iOS 27 上 presentLibrary selector 是否仍存在（install log present=1/0 驗證）。
- SpringBoard process 內 CAAnimation 實際幀率未實測。
9. **FloatingDock 次選路徑**：SBFloatingDockViewController 有
   `presentLibraryAnimated:completion:`（block，JS 可傳 null 試）、
   `libraryPresenter`（SBHModalLibraryPresenter）、`presentingLibrary`。
   https://headers.alexandra.lu/ios/17.0/header/System/Library/PrivateFrameworks/SpringBoardHome.framework/SpringBoardHome/SBFloatingDockViewController.h
10. **Cyanide 原理**：Terminus ANE kernel r/w + RemoteCall 在 SpringBoard
    執行 tweak code，記憶體內、respring 還原，非越獄。

## v35 research (2027-01-02, before coding)
- iOS 17.0 SBIconController.h: presentLibraryForIconManager:windowScene:animated:, presentLibraryFromOverlayControllerAnimated:completion:, isAppLibraryAllowed/Supported, mainDisplayWindowScene all exist. https://headers.alexandra.lu/ios/17.0/header/System/Library/PrivateFrameworks/SpringBoard.framework/SpringBoard/SBIconController.h
- Device iOS 27.0.1 probes: present=0 overlay=0 scene=0 allowed=0 supported=1 mgrVisible=1 mgrOverscroll=1 mgrOverlayVC=1. So ctrl present path removed/renamed on iOS 27; iOS 17 header does not apply.
- Crash root cause: JSExport protocol declares the absent selector, JS truthiness check passes, calling it resprings SpringBoard (crumb stock-open-pre, no stock-open-* after). Fix: gate stock calls on native r_responds probes passed to JS.
- Cyanide Disable App Library (springboard_tweaks.m): forces isAppLibrarySupported/Allowed zero, setMainDisplayLibraryViewVisible 0, trailing controller nil, _updateOverscrollModalLibraryForScrollToPresented 0, canPresent 0. So mgr visible/overscroll true while Disable on fights detached state; research v29: setVisible does not present by itself. Dropped both calls.
- SBFloatingDockViewController presentLibraryAnimated:completion: + libraryPresenter exist iOS 17 header, but iPhone FloatingDock only with iPad Dock tweak; not used. https://headers.alexandra.lu/ios/17.0/header/System/Library/PrivateFrameworks/SpringBoardHome.framework/SpringBoardHome/SBFloatingDockViewController.h
- SBTweaker Hide App Library removes page (substrate hooks, iOS 15+); no present-path evidence. https://github.com/kolbicz/SBTweaker
- v35 fallback: standard UIKit modal present of existing SBLibraryViewController from home VC, guarded parent/presenting nil, breadcrumb before call. Unverified on device.
