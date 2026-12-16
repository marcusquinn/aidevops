import { type ReactElement, type KeyboardEvent as ReactKeyboardEvent, type MouseEvent as ReactMouseEvent, useEffect, useState } from "react";
import { MachineRail, Sidebar } from "./AppNavigation";
import { Workspace } from "./AppWorkspace";
import type { ContrastPreference, ConversationMode, FontPreference, FontSizePreference, ShellMode, ThemePreference } from "./app-model";
import { DEFAULT_ACCENT_HUE, DEFAULT_CONTRAST, DEFAULT_FONT, DEFAULT_FONT_SIZE, fileRootBySurface, findSurface, findSurfaceSectionLabel, fontFamilyForPreference, fontSizeForPreference, getSystemTheme, isContrastPreference, isFontPreference, isFontSizePreference } from "./app-model";
import { DesktopStatusBar } from "./DesktopStatusBar";
import { ScreenshotCaptureNotificationHost } from "./ScreenshotCaptureNotification";
import { useAppNavigation } from "./useAppNavigation";
import { useGuiStatus } from "./useGuiStatus";
import { VaultAccessModal } from "./VaultAccessModal";

export { shouldPromptVaultSetup } from "./useGuiStatus";

interface WebKitBridgeWindow extends Window {
  webkit?: {
    messageHandlers?: {
      accentHue?: {
        postMessage: (hue: number) => void;
      };
    };
  };
}

type AppearanceStorage = Pick<Storage, "getItem" | "setItem">;
type ReadableAppearanceStorage = Pick<Storage, "getItem">;
type AppearanceStorageKey = (typeof appearanceStorageKeys)[keyof typeof appearanceStorageKeys];

export const appearanceStorageKeys = {
  accentHue: "aidevops-gui-accent-hue",
  contrast: "aidevops-gui-contrast",
  font: "aidevops-gui-font",
  fontSize: "aidevops-gui-font-size",
  machineRail: "aidevops-gui-show-machine-rail",
  showBorders: "aidevops-gui-show-borders",
  showNavCounts: "aidevops-gui-show-nav-counts",
  sidebarWidth: "aidevops-gui-sidebar-width",
  theme: "aidevops-gui-theme",
} as const;

const defaultSidebarWidth = 302;
const minSidebarWidth = 300;
const maxSidebarWidth = 520;
export const loadingSkeletonPanelLabels = ["machine rail", "sidebar", "workspace", "status bar"] as const;
export const loadingBrandGlyph = "compact prompt status";
const loadingMachineOrbs = [
  { className: "loading-orb loading-orb-active", key: "machine-orb-local" },
  { className: "loading-orb loading-orb-folder", key: "machine-orb-folder" },
] as const;
const loadingSidebarNavGroups = [
  {
    key: "nav-group-infrastructure",
    items: [
      { badge: true, key: "nav-devices", widthClass: "loading-nav-label-sm" },
      { badge: false, key: "nav-apps", widthClass: "loading-nav-label-md" },
      { badge: true, key: "nav-vpns", widthClass: "loading-nav-label-lg" },
      { badge: false, key: "nav-install", widthClass: "loading-nav-label-md" },
    ],
  },
  {
    key: "nav-group-development",
    items: [
      { badge: false, key: "nav-sessions", widthClass: "loading-nav-label-lg" },
      { badge: false, key: "nav-workers", widthClass: "loading-nav-label-md" },
      { badge: false, key: "nav-git", widthClass: "loading-nav-label-sm" },
    ],
  },
] as const;
const loadingAppearanceSegmentKeys = ["seg-a", "seg-b", "seg-c"] as const;
const loadingAppearanceSwitchKeys = ["switch-borders", "switch-counts"] as const;
const loadingRangeTickKeys = ["tick-xs", "tick-s", "tick-m", "tick-lg", "tick-xl"] as const;
const loadingHeaderActionKeys = [
  { className: "loading-circle", key: "header-tour" },
  { className: "loading-circle", key: "header-notifications" },
  { className: "loading-circle", key: "header-assistant" },
  { className: "loading-circle loading-circle-avatar", key: "header-profile" },
] as const;
const loadingMetricCardKeys = ["loading-metric-a", "loading-metric-b", "loading-metric-c", "loading-metric-d"] as const;
const loadingPlannedCardKeys = [
  "loading-planned-a",
  "loading-planned-b",
  "loading-planned-c",
  "loading-planned-d",
  "loading-planned-e",
  "loading-planned-f",
  "loading-planned-g",
  "loading-planned-h",
] as const;
const loadingStatusSegments = [
  { className: "loading-status-xs", key: "status-state" },
  { className: "loading-status-lg", key: "status-mode" },
  { className: "loading-status-sm", key: "status-version" },
  { className: "loading-status-md", key: "status-local-repos" },
  { className: "loading-status-md", key: "status-remote-repos" },
  { className: "loading-status-xl", key: "status-secrets" },
  { className: "loading-status-md", key: "status-vault" },
  { className: "loading-status-lg", key: "status-providers" },
  { className: "loading-status-md", key: "status-updates" },
] as const;

export interface StoredAppearancePreferences {
  accentHue: number;
  contrastPreference: ContrastPreference;
  fontPreference: FontPreference;
  fontSizePreference: FontSizePreference;
  machineRailVisible: boolean;
  showBorders: boolean;
  showNavCounts: boolean;
  themePreference: ThemePreference;
}

export function readStoredAppearancePreferences(storage: ReadableAppearanceStorage | undefined = browserLocalStorage(), isDesktopShell = isMacosDesktopBrowser()): StoredAppearancePreferences {
  const savedTheme = storage?.getItem(appearanceStorageKeys.theme);
  const savedAccentHue = Number.parseInt(storage?.getItem(appearanceStorageKeys.accentHue) ?? "", 10);
  const savedContrast = storage?.getItem(appearanceStorageKeys.contrast) ?? null;
  const savedFont = storage?.getItem(appearanceStorageKeys.font) ?? null;
  const savedFontSize = storage?.getItem(appearanceStorageKeys.fontSize) ?? null;

  return {
    accentHue: Number.isFinite(savedAccentHue) && savedAccentHue >= 0 && savedAccentHue <= 359 ? savedAccentHue : DEFAULT_ACCENT_HUE,
    contrastPreference: isContrastPreference(savedContrast) ? savedContrast : DEFAULT_CONTRAST,
    fontPreference: isFontPreference(savedFont) ? savedFont : DEFAULT_FONT,
    fontSizePreference: isFontSizePreference(savedFontSize) ? savedFontSize : DEFAULT_FONT_SIZE,
    machineRailVisible: isDesktopShell ? readStoredBoolean(storage, appearanceStorageKeys.machineRail, true) : true,
    showBorders: readStoredBoolean(storage, appearanceStorageKeys.showBorders, true),
    showNavCounts: readStoredBoolean(storage, appearanceStorageKeys.showNavCounts, true),
    themePreference: savedTheme === "system" || savedTheme === "light" || savedTheme === "dark" ? savedTheme : "system",
  };
}

export function App(): ReactElement {
  const [storedAppearancePreferences] = useState<StoredAppearancePreferences>(() => readStoredAppearancePreferences());
  const [themePreference, setThemePreference] = useState<ThemePreference>(storedAppearancePreferences.themePreference);
  const [accentHue, setAccentHue] = useState(storedAppearancePreferences.accentHue);
  const [contrastPreference, setContrastPreference] = useState<ContrastPreference>(storedAppearancePreferences.contrastPreference);
  const [fontPreference, setFontPreference] = useState<FontPreference>(storedAppearancePreferences.fontPreference);
  const [fontSizePreference, setFontSizePreference] = useState<FontSizePreference>(storedAppearancePreferences.fontSizePreference);
  const [machineRailVisible, setMachineRailVisible] = useState(storedAppearancePreferences.machineRailVisible);
  const [showNavCounts, setShowNavCounts] = useState(storedAppearancePreferences.showNavCounts);
  const [showBorders, setShowBorders] = useState(storedAppearancePreferences.showBorders);
  const [shellMode, setShellMode] = useState<ShellMode>("devices");
  const [conversationMode, setConversationMode] = useState<ConversationMode>("ai");
  const [selectedLocalRepoIndex, setSelectedLocalRepoIndex] = useState(0);
  const [selectedSessionId, setSelectedSessionId] = useState<string | undefined>();
  const [systemTheme, setSystemTheme] = useState<"light" | "dark">("light");
  const { activeSurface, canGoBack, canGoForward, goBack, goForward, setActiveSurface } = useAppNavigation();
  const { markVaultTerminalLaunch, refreshStatus, setVaultDialogIntent, status, statusLoading, vaultDialogIntent } = useGuiStatus();
  const resolvedTheme = themePreference === "system" ? systemTheme : themePreference;
  const activeItem = findSurface(activeSurface);
  const activeSectionLabel = findSurfaceSectionLabel(activeSurface);
  const fileRoot = fileRootBySurface[activeSurface];

  useEffect(() => {
    const isMacosDesktop = isMacosDesktopBrowser();
    const toggleMachineRail = () => setMachineRailVisible((current) => !current);

    if (isMacosDesktop) {
      document.documentElement.dataset.desktopShell = "macos";
    } else {
      delete document.documentElement.dataset.desktopShell;
    }
    delete document.documentElement.dataset.machineRail;

    const mediaQuery = window.matchMedia("(prefers-color-scheme: dark)");
    const updateSystemTheme = () => setSystemTheme(getSystemTheme());
    updateSystemTheme();
    mediaQuery.addEventListener("change", updateSystemTheme);
    window.addEventListener("aidevops:toggle-machine-rail", toggleMachineRail);

    return () => {
      mediaQuery.removeEventListener("change", updateSystemTheme);
      window.removeEventListener("aidevops:toggle-machine-rail", toggleMachineRail);
    };
  }, []);

  useEffect(() => {
    document.documentElement.dataset.theme = resolvedTheme;
    document.documentElement.style.colorScheme = resolvedTheme;
    persistAppearancePreference(appearanceStorageKeys.theme, themePreference);
  }, [resolvedTheme, themePreference]);

  useEffect(() => {
    document.documentElement.style.setProperty("--accent-hue", String(accentHue));
    persistAppearancePreference(appearanceStorageKeys.accentHue, String(accentHue));
    sendNativeAccentHue(accentHue);
  }, [accentHue]);

  useEffect(() => {
    document.documentElement.dataset.contrast = contrastPreference;
    persistAppearancePreference(appearanceStorageKeys.contrast, contrastPreference);
  }, [contrastPreference]);

  useEffect(() => {
    document.documentElement.style.setProperty("--font-family-app", fontFamilyForPreference(fontPreference));
    persistAppearancePreference(appearanceStorageKeys.font, fontPreference);
  }, [fontPreference]);

  useEffect(() => {
    document.documentElement.style.setProperty("--font-size-app", fontSizeForPreference(fontSizePreference));
    persistAppearancePreference(appearanceStorageKeys.fontSize, fontSizePreference);
  }, [fontSizePreference]);

  useEffect(() => {
    persistAppearancePreference(appearanceStorageKeys.showNavCounts, String(showNavCounts));
  }, [showNavCounts]);

  useEffect(() => {
    document.documentElement.dataset.borders = showBorders ? "visible" : "hidden";
    persistAppearancePreference(appearanceStorageKeys.showBorders, String(showBorders));
  }, [showBorders]);

  useEffect(() => {
    persistAppearancePreference(appearanceStorageKeys.machineRail, String(machineRailVisible));
  }, [machineRailVisible]);

  useEffect(() => {
    setSelectedLocalRepoIndex((current) => Math.min(current, Math.max(0, status.data.local_repos.repos.length - 1)));
  }, [status.data.local_repos.repos.length]);

  return (
    <main className={machineRailVisible ? "app-shell" : "app-shell machine-rail-collapsed"} aria-busy={statusLoading}>
      <div className="desktop-titlebar-tagline" aria-hidden="true">Your data protected. Your systems managed. Your creations published.</div>
      <ScreenshotCaptureNotificationHost />
      {machineRailVisible ? <MachineRail machine={status.data.machine} /> : null}
      <Sidebar
        activeSurface={activeSurface}
        accentHue={accentHue}
        contrastPreference={contrastPreference}
        conversationMode={conversationMode}
        fontSizePreference={fontSizePreference}
        fontPreference={fontPreference}
        onVaultRequest={(intent) => setVaultDialogIntent(intent)}
        selectedLocalRepoIndex={selectedLocalRepoIndex}
        selectedSessionId={selectedSessionId}
        setAccentHue={setAccentHue}
        setContrastPreference={setContrastPreference}
        setActiveSurface={setActiveSurface}
        setConversationMode={setConversationMode}
        setFontSizePreference={setFontSizePreference}
        setFontPreference={setFontPreference}
        setSelectedLocalRepoIndex={setSelectedLocalRepoIndex}
        setSelectedSessionId={setSelectedSessionId}
        setShellMode={setShellMode}
        setShowBorders={setShowBorders}
        setShowNavCounts={setShowNavCounts}
        setThemePreference={setThemePreference}
        shellMode={shellMode}
        showBorders={showBorders}
        showNavCounts={showNavCounts}
        status={status.data}
        themePreference={themePreference}
      />
      <SidebarResizeHandle />
      <Workspace
        activeItem={activeItem}
        activeSectionLabel={activeSectionLabel}
        activeSurface={activeSurface}
        canGoBack={canGoBack}
        canGoForward={canGoForward}
        conversationMode={conversationMode}
        fileRoot={fileRoot}
        goBack={goBack}
        goForward={goForward}
        onVaultRequest={(intent) => setVaultDialogIntent(intent)}
        selectedLocalRepoIndex={selectedLocalRepoIndex}
        selectedSessionId={selectedSessionId}
        setActiveSurface={setActiveSurface}
        setConversationMode={setConversationMode}
        setSelectedLocalRepoIndex={setSelectedLocalRepoIndex}
        setSelectedSessionId={setSelectedSessionId}
        setShellMode={setShellMode}
        shellMode={shellMode}
        status={status.data}
      />
      <DesktopStatusBar status={status.data} />
      {vaultDialogIntent ? <VaultAccessModal intent={vaultDialogIntent} onClose={() => setVaultDialogIntent(null)} onRefresh={refreshStatus} onTerminalLaunch={markVaultTerminalLaunch} vault={status.data.vault} /> : null}
    </main>
  );
}

export function AppLoadingSkeleton({ machineRailVisible }: { machineRailVisible: boolean }): ReactElement {
  return (
    <main className={machineRailVisible ? "app-shell app-loading-shell" : "app-shell app-loading-shell machine-rail-collapsed"} aria-busy="true" aria-label="Loading aidevops interface">
      <div className="desktop-titlebar-tagline loading-titlebar-slot" aria-hidden="true">
        <span className="loading-line loading-titlebar" />
      </div>
      <LoadingBrandOverlay />
      {machineRailVisible ? (
        <aside className="machine-rail loading-panel" aria-label={loadingSkeletonPanelLabels[0]}>
          {loadingMachineOrbs.map((orb) => <span aria-hidden="true" className={orb.className} key={orb.key} />)}
        </aside>
      ) : null}
      <aside className="app-sidebar loading-panel" aria-label={loadingSkeletonPanelLabels[1]}>
        <div className="loading-sidebar-header" aria-hidden="true">
          <div className="loading-brand-lockup">
            <span className="loading-logo" />
            <span className="loading-line loading-brand-name" />
          </div>
          <div className="loading-icon-switch">
            <span className="loading-switch-pill active" />
            <span className="loading-switch-pill" />
          </div>
        </div>
        <div className="loading-sidebar-content" aria-hidden="true">
          <div className="loading-mode-tabs">
            <span className="loading-mode-tab active" />
            <span className="loading-mode-tab" />
          </div>
          <div className="loading-nav-item active">
            <span className="loading-nav-icon" />
            <span className="loading-line loading-nav-label loading-nav-label-md" />
          </div>
          {loadingSidebarNavGroups.map((group) => (
            <div className="loading-nav-group" key={group.key}>
              <span className="loading-line loading-group-heading" />
              {group.items.map((item) => (
                <div className="loading-nav-item" key={item.key}>
                  <span className="loading-nav-icon" />
                  <span className={`loading-line loading-nav-label ${item.widthClass}`} />
                  {item.badge ? <span className="loading-nav-badge" /> : null}
                </div>
              ))}
            </div>
          ))}
        </div>
        <div className="loading-sidebar-footer" aria-hidden="true">
          <div className="loading-appearance-tab">
            <span className="loading-line loading-appearance-title" />
          </div>
          <div className="loading-appearance-body">
            <div className="loading-segmented">
              {loadingAppearanceSegmentKeys.map((key, index) => <span className={index === 0 ? "loading-segment active" : "loading-segment"} key={`theme-${key}`} />)}
            </div>
            <div className="loading-control-group">
              <div className="loading-control-heading">
                <span className="loading-line loading-control-label loading-control-label-sm" />
                <span className="loading-number-box" />
                <span className="loading-reset-box" />
              </div>
              <span className="loading-slider-track" />
            </div>
            <div className="loading-control-group">
              <span className="loading-line loading-control-label" />
              <div className="loading-segmented">
                {loadingAppearanceSegmentKeys.map((key, index) => <span className={index === 0 ? "loading-segment active" : "loading-segment"} key={`contrast-${key}`} />)}
              </div>
            </div>
            {loadingAppearanceSwitchKeys.map((key) => (
              <div className="loading-switch-row" key={key}>
                <span className="loading-line loading-control-label loading-control-label-lg" />
                <span className="loading-toggle active" />
              </div>
            ))}
            <div className="loading-control-group">
              <span className="loading-line loading-control-label" />
              <span className="loading-slider-track" />
              <div className="loading-range-ticks">
                {loadingRangeTickKeys.map((key) => <span className="loading-range-tick" key={key} />)}
              </div>
            </div>
            <div className="loading-control-group">
              <span className="loading-line loading-control-label loading-control-label-sm" />
              <div className="loading-stepper-row">
                <span className="loading-stepper-btn" />
                <span className="loading-select-box" />
                <span className="loading-stepper-btn" />
              </div>
            </div>
          </div>
        </div>
      </aside>
      <SidebarResizeHandle />
      <section className="app-inset loading-panel" aria-label={loadingSkeletonPanelLabels[2]}>
        <div className="workspace-header loading-workspace-header" aria-hidden="true">
          <div className="loading-header-title">
            <span className="loading-icon" />
            <div className="loading-header-title-copy">
              <span className="loading-line loading-header-eyebrow" />
              <span className="loading-line loading-header-heading" />
            </div>
          </div>
          <div className="loading-header-center">
            <span className="loading-history-controls" />
            <span className="loading-search" />
          </div>
          <div className="loading-header-actions">
            {loadingHeaderActionKeys.map((action) => <span className={action.className} key={action.key} />)}
          </div>
        </div>
        <div className="loading-workspace-body" aria-hidden="true">
          <div className="loading-hero-panel">
            <span className="loading-line loading-hero-eyebrow" />
            <span className="loading-line loading-line-hero" />
            <span className="loading-line loading-hero-desc" />
          </div>
          <div className="loading-metric-grid">
            {loadingMetricCardKeys.map((key) => (
              <div className="loading-metric-card" key={key}>
                <span className="loading-line loading-card-eyebrow" />
                <span className="loading-line loading-card-value" />
                <span className="loading-line loading-card-detail" />
              </div>
            ))}
          </div>
          <div className="loading-section-panel">
            <div className="loading-section-heading">
              <span className="loading-line loading-section-eyebrow" />
              <span className="loading-line loading-section-title" />
            </div>
            <div className="loading-planned-grid">
              {loadingPlannedCardKeys.map((key) => (
                <div className="loading-planned-card" key={key}>
                  <span className="loading-line loading-card-eyebrow" />
                  <span className="loading-line loading-card-title" />
                  <span className="loading-line loading-card-detail" />
                </div>
              ))}
            </div>
          </div>
        </div>
      </section>
      <div className="desktop-status-bar loading-status-bar" aria-label={loadingSkeletonPanelLabels[3]} role="status">
        <span aria-hidden="true" className="loading-dot" />
        {loadingStatusSegments.map((segment) => <span aria-hidden="true" className={`loading-line ${segment.className}`} key={segment.key} />)}
      </div>
    </main>
  );
}

function LoadingBrandOverlay(): ReactElement {
  return (
    <div className="loading-brand-overlay" aria-label="Starting aidevops" role="status">
      <span className="loading-brand-mark" aria-hidden="true">
        <span className="loading-brand-chevron">&gt;</span>
        <span className="loading-brand-cursor">_</span>
      </span>
      <span className="loading-brand-status">Preparing local GUI</span>
    </div>
  );
}

export function clampSidebarWidth(width: number): number {
  return Math.min(maxSidebarWidth, Math.max(minSidebarWidth, Math.round(width)));
}

function SidebarResizeHandle(): ReactElement {
  const [sidebarWidth, setSidebarWidth] = useState(() => readStoredSidebarWidth());

  useEffect(() => {
    document.documentElement.style.setProperty("--sidebar-width", `${sidebarWidth}px`);
    persistAppearancePreference(appearanceStorageKeys.sidebarWidth, String(sidebarWidth));
  }, [sidebarWidth]);

  const startSidebarResize = (event: ReactMouseEvent<HTMLElement>) => {
    const startX = event.clientX;
    const startWidth = sidebarWidth;
    const resizeSidebar = (moveEvent: MouseEvent) => setSidebarWidth(clampSidebarWidth(startWidth + moveEvent.clientX - startX));
    const stopResize = () => {
      document.documentElement.classList.remove("resizing-sidebar");
      window.removeEventListener("mousemove", resizeSidebar);
      window.removeEventListener("mouseup", stopResize);
    };

    event.preventDefault();
    document.documentElement.classList.add("resizing-sidebar");
    window.addEventListener("mousemove", resizeSidebar);
    window.addEventListener("mouseup", stopResize);
  };

  const resizeSidebarWithKeyboard = (event: ReactKeyboardEvent<HTMLElement>) => {
    if (event.key === "ArrowLeft" || event.key === "ArrowRight") {
      event.preventDefault();
      setSidebarWidth((current) => clampSidebarWidth(current + (event.key === "ArrowRight" ? 16 : -16)));
    }

    if (event.key === "Home" || event.key === "End") {
      event.preventDefault();
      setSidebarWidth(event.key === "Home" ? minSidebarWidth : maxSidebarWidth);
    }
  };

  return <hr aria-label="Resize sidebar" aria-orientation="vertical" aria-valuemax={maxSidebarWidth} aria-valuemin={minSidebarWidth} aria-valuenow={sidebarWidth} className="sidebar-resize-handle" onKeyDown={resizeSidebarWithKeyboard} onMouseDown={startSidebarResize} tabIndex={0} />;
}

function readStoredSidebarWidth(storage: ReadableAppearanceStorage | undefined = browserLocalStorage()): number {
  const savedWidth = Number.parseInt(storage?.getItem(appearanceStorageKeys.sidebarWidth) ?? "", 10);
  return Number.isFinite(savedWidth) ? clampSidebarWidth(savedWidth) : defaultSidebarWidth;
}

function sendNativeAccentHue(hue: number): void {
  const webkit = (window as WebKitBridgeWindow).webkit;
  webkit?.messageHandlers?.accentHue?.postMessage(hue);
}

function browserLocalStorage(): AppearanceStorage | undefined {
  if (typeof window === "undefined") {
    return undefined;
  }

  try {
    return window.localStorage;
  } catch {
    return undefined;
  }
}

function isMacosDesktopBrowser(): boolean {
  if (typeof window === "undefined") {
    return false;
  }

  return new URLSearchParams(window.location.search).get("desktop") === "macos";
}

function persistAppearancePreference(key: AppearanceStorageKey, value: string): void {
  try {
    browserLocalStorage()?.setItem(key, value);
  } catch {
    // Ignore unavailable storage so the local GUI can still render.
  }
}

function readStoredBoolean(storage: ReadableAppearanceStorage | undefined, key: AppearanceStorageKey, fallback: boolean): boolean {
  const savedValue = storage?.getItem(key);

  if (savedValue === "false") {
    return false;
  }

  if (savedValue === "true") {
    return true;
  }

  return fallback;
}
