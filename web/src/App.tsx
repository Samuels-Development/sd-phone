import { lazy, Suspense, useCallback, useEffect, useMemo, useRef, useState } from 'react';
import type { CSSProperties } from 'react';

import { device } from '@device';
import { gridFor, gridForDock } from '@/device/grid';
import { refitLayout } from '@/shell/widgets/geometry';
import { isCustomPaletteId, rampFor, rampVars } from '@/apps/settings/appearance/paletteRamp';
import { accentVars } from '@/apps/settings/appearance/accentRamp';
import { demoAdminOnly } from '@/core/demo';
import { registerRuntimeLocales, setAppLabelSource, t } from '@/i18n';
import { useDirectionStore } from '@/stores/directionStore';
import { CallLayer } from '@/apps/phone/CallLayer';
import { CallPeekBanner } from '@/apps/phone/CallPeekBanner';
import { useCallRing } from '@/apps/phone/calls/useCallRing';
import { applyNearbyRings } from '@/apps/phone/calls/nearbyRing';
import { BannerHost, NotificationHost, resolveNotifText, type NotificationItem } from '@/shell/Notifications';
import { AirShareCard, type AirShareRequest } from '@/shared/AirShare';
import type { SignRequestData } from '@/apps/documents/SignRequestLayer';
import { ReceivedIdLayer } from '@/shell/ReceivedIdLayer';
import { ScannedMedicalLayer } from '@/shell/ScannedMedicalLayer';
import { useIdStore } from '@/stores/idStore';
import { ControlCenter, ControlCenterHotzone } from '@/shell/ControlCenter';
import { NotificationCenter, NotificationCenterHotzone } from '@/shell/NotificationCenter';
import { MusicProvider, useMusicOpenSignal } from '@/apps/music/MusicContext';
import { LockscreenWidgetsProvider } from '@/shell/LockscreenWidgetsContext';
import { useBodycamActive, useCctvActive } from '@/apps/mdt/overlayActive';
import { ryDevDataHidden, ryDevToggleData } from '@/apps/ryde/data';
import { asAppId, isPreviewApp, preloadApp, preloadApps, setPreloadPaused, type AppId } from '@/shell/appRegistry';
import { AppSwitcher } from '@/shell/AppSwitcher';
import { asDesign } from '@/shell/shells';
import { HOME_HOLD_MS, HOME_HOLD_SLOP, holdAction, swipeAction, tapAction, type HomeAction } from '@/shell/homeGesture';
import { AppDeck, FullscreenStage, type DeckAppCtx } from '@/shell/AppDeck';
import { deckHeld } from '@/shell/deckActive';
import { Homescreen }  from '@/shell/Homescreen';
import { useBadgeStore } from '@/stores/badgeStore';
import { DEFAULT_PREF, prefFor, useNotifPrefsStore } from '@/stores/notifPrefsStore';
import { setLockNotifs, setNotifs, useNotificationStore } from '@/stores/notificationStore';
import { useInstalledAppsStore } from '@/stores/installedAppsStore';
import { useBatteryStore } from '@/stores/batteryStore';
import { useWidgetData } from '@/stores/widgetDataStore';
import { useSessionStore } from '@/stores/sessionStore';
import { useDownloadStore, useDownloadingIds } from '@/stores/downloadStore';
import { useLocaleStore } from '@/stores/localeStore';
import { HomeIndicator } from '@/shell/HomeIndicator';
import { Lockscreen }  from '@/shell/Lockscreen';
import { PhoneShell }  from '@/shell/PhoneShell';
import { BootReplayButton, setBootScreenEnabled } from '@/shell/BootSplash';
import { StatusBar }   from '@/shell/StatusBar';
import { useAutoContrast } from '@/shell/useAutoContrast';
import { VolumeHUD }   from '@/shell/VolumeHUD';
import type { SetupResult } from '@/shell/SetupFlow';
import { isKeyboardCaptured } from '@/hooks/useKeyboardCapture';
import { useNuiEvent } from '@/hooks/useNuiEvent';
import { isGameClock, useGameClockStore } from '@/stores/gameClockStore';
import { clearSessionState, seedSessionState } from '@/hooks/useSessionState';
import { onOpenAt, onOpenMail, onOpenMaps, onOpenMessages, requestOpenMail } from '@/shell/deeplink';
import { fetchNui, isFiveM } from '@/core/nui';
import { usePhoneReset, type PhoneResetScope } from '@/core/phoneReset';
import { resetAuth } from '@/stores/authStore';
import { setMailDomain } from '@/core/accountsApi';
import { setCasinoGames } from '@/apps/casino/casinoApi';
import { setMusicSources } from '@/apps/music/data';
import { setNumberFormat } from '@/lib/phone';
import { cancelSmoothScroll, shiftWheelDelta, smoothScrollBy, verticalScrollerFor, wheelDelta } from '@/lib/wheel';
import { voiceHub, setLocalTalking } from '@/media/nearbyVoice';
import { useMusicLibrary } from '@/stores/musicLibraryStore';
import { DEFAULT_FRAME_COLOR } from '@/shell/frameColors';
import { ThemeProvider, useTheme, useThemeStore } from '@/stores/themeStore';
import { useCallStore } from '@/stores/callStore';
import type { AppDef, SimStatePush } from '@/core/types';
import { listInstalledApps, installApp, uninstallApp, loadHomeLayout, saveHomeLayout, parseLayout, type SavedLayout } from '@/apps/appstore/appsApi';
import { clearCustomInstalled, customToAppDef, isCustomApp, isCustomInstalled, setCustomAppsProfile, setCustomInstalled, useCustomApps, useCustomAppsStore, withCustomInstalled } from '@/stores/customAppsStore';
import { resolveWallpaper } from '@/shell/wallpapers';
import { NoSimScreen } from '@/shell/NoSimScreen';
import { useNoService, useNoSim, useSimStore } from '@/stores/simStore';
import { useFoldOpen, useFoldStore } from '@/stores/foldStore';
import { requestFold } from '@/shell/foldSnapshot';
import { useSplitId, useSplitSide, useSplitStore } from '@/stores/splitStore';
import { useNoServiceArea, useServiceBars, useServiceStore } from '@/stores/serviceStore';
import { useWifiConnected, useWifiStore } from '@/stores/wifiStore';
import { useBluetoothStore } from '@/stores/bluetoothStore';
import { resetContacts, syncSimNumber } from '@/stores/contactsStore';
import { resetMessagesCache } from '@/shared/chat/messagesApi';
import { resetPhotosCache } from '@/core/photosApi';
import { playOnce, startRingtone } from '@/apps/settings/tonePlayer';
import { resolveTone } from '@/apps/settings/tones';
import { AlarmRinging, AlarmPeekBanner } from '@/apps/clock/AlarmRinging';
import { alarmsSnapshot, disableAlarm, hydrateAlarms, onAlarmsReset, onTestAlarm, resetAlarms, useAlarms } from '@/stores/alarmStore';
import { tmFinish, useTimer } from '@/stores/timerStore';
import { isRepeating } from '@/apps/clock/data';
import type { AlarmDef } from '@/apps/clock/data';

setAppLabelSource(() => useThemeStore.getState().appLabels);

const PEEK_FALLBACK_WALL = 'lockscreen.jpg';


const RESET_KEEPS_LOCAL = ['sd-phone:setup:', 'sd-phone:auth:', 'sd-phone:music:lib', 'sd-phone:cookie:'];

const APP_CLOSE_MS = 300;

const SETUP_KEY_BASE = 'sd-phone:setup:v1';

let setupProfile = '';

type DownloadEntry = { id: string; profile?: string; downloadProfile?: string };

function sameContent<T>(a: T, b: T): boolean {
    return a === b || JSON.stringify(a) === JSON.stringify(b);
}

function sameSet(a: ReadonlySet<string>, b: ReadonlySet<string>): boolean {
    if (a === b) return true;
    if (a.size !== b.size) return false;
    for (const v of a) if (!b.has(v)) return false;
    return true;
}

function customAppsProfileFor(sim?: SimStatePush): string | undefined {
    if (!sim?.enabled) return undefined;
    if (sim.device) return sim.profile;
    return sim.hasSim ? sim.number : undefined;
}

const AdminPanel  = lazy(() => import('@/admin/AdminPanel').then(m => ({ default: m.AdminPanel })));
const PayphoneUI  = lazy(() => import('@/payphone/PayphoneUI').then(m => ({ default: m.PayphoneUI })));
const CaseStoreUI = lazy(() => import('@/casestore/CaseStoreUI').then(m => ({ default: m.CaseStoreUI })));
const PhoneStoreUI = lazy(() => import('@/phonestore/PhoneStoreUI').then(m => ({ default: m.PhoneStoreUI })));
const RaceOverlay = lazy(() => import('@/apps/racing/hud/RaceOverlay').then(m => ({ default: m.RaceOverlay })));
const SetupFlow        = lazy(() => import('@/shell/SetupFlow').then(m => ({ default: m.SetupFlow })));
const SignRequestLayer = lazy(() => import('@/apps/documents/SignRequestLayer').then(m => ({ default: m.SignRequestLayer })));
const CctvOverlay      = lazy(() => import('@/apps/mdt/CctvOverlay').then(m => ({ default: m.CctvOverlay })));
const BodycamOverlay   = lazy(() => import('@/apps/mdt/BodycamOverlay').then(m => ({ default: m.BodycamOverlay })));

function setSetupProfile(number: string | null | undefined): void {
    setupProfile = number ?? '';
}
function SETUP_KEY(): string {
    return setupProfile ? `${SETUP_KEY_BASE}:${setupProfile}` : SETUP_KEY_BASE;
}

interface SetupSaved {
    completed:  boolean;
    language?:  string;
    pin?:       string | null;
    faceUnlock?: boolean;
    theme?:     'light' | 'dark';
    wallpaper?: string;
}

function loadSetup(): SetupSaved {
    if (!device.setup) return { completed: true };
    try {
        const raw = window.localStorage.getItem(SETUP_KEY());
        if (raw) {
            const parsed = JSON.parse(raw) as SetupSaved;
            if (parsed && typeof parsed.completed === 'boolean') return parsed;
        }
    } catch {}
    return { completed: false };
}

function saveSetup(s: SetupSaved): void {
    if (!device.setup) return;
    try { window.localStorage.setItem(SETUP_KEY(), JSON.stringify(s)); } catch {}
}

interface ViewState {
    apps:          AppDef[];
    dock:          string[];
    firstPageApps: number;
    wallpaperHome: string;
    wallpaperLock: string;
    carrier:       string;
    signal:        number;
    showWifi:      boolean;
    use24h:        boolean;
    showDate:      boolean;
}

const SERVER_BADGE_APPS = new Set<AppId>(['messages', 'phone', 'mail', 'groups', 'photogram', 'birdy', 'vibez']);

const RECENTS_CAP = 10;

function AppResumeStage({ hasApp }: { hasApp: boolean }) {
    const fxRef = useRef(hasApp);
    return (
        <div className="absolute inset-0 z-10" style={{ pointerEvents: 'none' }}>
            <FullscreenStage
                mainAnim={fxRef.current ? 'app-resume-in 0.34s cubic-bezier(0.3,0.9,0.4,1) both' : undefined}
            />
        </div>
    );
}

const RETAIN_CAP = RECENTS_CAP;

const RETAIN_IDLE_MS = 3 * 60_000;

const ALARM_TEST_ID = '__alarm_test__';

// How long an alarm rings before it stops by itself (iOS-style), when nobody acts on it.
const ALARM_RING_MAX_MS = 2 * 60_000;

const NON_TEXT_INPUT_TYPES = new Set([
    'range', 'checkbox', 'radio', 'button', 'submit', 'reset', 'file', 'color', 'image',
]);

/**
 * Everything the page keeps between app visits that belongs to whoever owns the phone: the
 * Messages list and Photos first page shown while a fresh load runs, and every app's session
 * state (drafts, the open conversation, scroll spots). Left in place, a SIM or character switch
 * showed the previous owner's chats and gallery until the new load landed, or for good when it
 * failed.
 */
function resetProfileCaches(): void {
    resetMessagesCache();
    resetPhotosCache();
    clearSessionState('');
}

function isTextEntry(el: EventTarget | null): boolean {
    const t = el as HTMLElement | null;
    if (!t) return false;
    if (t.tagName === 'INPUT') return !NON_TEXT_INPUT_TYPES.has((t as HTMLInputElement).type);
    return t.tagName === 'TEXTAREA' || t.isContentEditable;
}

export function App() {
    return (
        <ThemeProvider>
            <LockscreenWidgetsProvider>
                <MusicProvider>
                    {!demoAdminOnly && <AppContent />}
                    <Suspense fallback={null}>
                        {device.admin && <AdminPanel />}
                        {!demoAdminOnly && device.payphone && <PayphoneUI />}
                        {!demoAdminOnly && <CaseStoreUI />}
                        {!demoAdminOnly && <PhoneStoreUI />}
                        {!demoAdminOnly && device.id === 'phone' && <RaceOverlay />}
                    </Suspense>
                </MusicProvider>
            </LockscreenWidgetsProvider>
        </ThemeProvider>
    );
}

function AppContent() {
    const cctvActive = useCctvActive();
    const bodycamActive = useBodycamActive();
    const { theme, darkTheme, lightTheme, accent, customPalettes, wallpaperLock, wallpaperHome, setTheme, setWallpaper, statusLightOverride, statusBarAutoLight, hideHomeIndicator, airplaneMode, focus, rotationLock, hour24, setHour24, setSecurity, appLabels, homeDensity, dockStyle } = useTheme('theme', 'darkTheme', 'lightTheme', 'accent', 'wallpaperLock', 'wallpaperHome', 'setTheme', 'setWallpaper', 'statusLightOverride', 'statusBarAutoLight', 'hideHomeIndicator', 'airplaneMode', 'focus', 'rotationLock', 'hour24', 'setHour24', 'setSecurity', 'customPalettes', 'appLabels', 'homeDensity', 'dockStyle');
    const activeThemeId = theme === 'dark' ? darkTheme : lightTheme;
    const themeVars = useMemo(() => {
        const vars: Record<string, string> = accentVars(theme === 'dark' ? 'dark' : 'light', accent);
        if (isCustomPaletteId(activeThemeId)) {
            const palette = customPalettes.find(p => p.id === activeThemeId);
            if (palette) Object.assign(vars, rampVars(rampFor(palette.mode, palette)));
        }
        return vars as CSSProperties;
    }, [activeThemeId, customPalettes, accent, theme]);
    const locale = useLocaleStore(s => s.locale);
    useEffect(() => { useLocaleStore.getState().hydrate(); }, []);
    useEffect(() => { void useNotifPrefsStore.getState().hydrate(); }, []);

    const customApps = useCustomApps();
    const customDefs = useMemo(() => customApps.map(customToAppDef), [customApps]);
    useEffect(() => { useCustomAppsStore.getState().hydrate(); }, []);
    useNuiEvent('sd-phone:gameClock', useCallback((data) => {
        if (isGameClock(data)) useGameClockStore.getState().setClock(data);
    }, []));

    useNuiEvent('customApps:set', useCallback((data) => {
        useCustomAppsStore.getState().setAll(data ?? []);
    }, []));

    const [view,            setView]            = useState<ViewState | null>(null);
    const [entering,        setEntering]        = useState(false);
    const [leaving,         setLeaving]         = useState(false);
    const [locked,          setLocked]          = useState<boolean>(true);
    const [flashlightOn,    setFlashlightOn]    = useState(false);
    const [homeEditing,     setHomeEditing]     = useState(false);
    const [setupHello,      setSetupHello]      = useState(true);
    const [finishingSetup,  setFinishingSetup]  = useState(false);
    const [ccOpen,          setCcOpen]          = useState(false);
    const [ccWifi,          setCcWifi]          = useState(true);
    const [unlockTrigger,   setUnlockTrigger]   = useState(0);
    const [launchTrigger,   setLaunchTrigger]   = useState(0);
    const pendingCcApp                          = useRef<string | null>(null);
    const pendingLaunchLink                     = useRef<Record<string, unknown> | undefined>(undefined);
    const lastSimNumberRef                      = useRef<string | null>(null);
    const customAppsProfileRevisionRef          = useRef(0);
    const appProfileRef                         = useRef<string | undefined>(undefined);
    const downloadProfileRef                    = useRef<string | undefined>(undefined);
    const appProfileReadyRef                    = useRef(false);
    const pendingJobUninstallsRef                = useRef(new Set<string>());
    const uninstallCustomAppRef                  = useRef<(id: string) => void>(() => {});
    const flushPendingJobUninstalls = useCallback(() => {
        if (!appProfileReadyRef.current) return;
        for (const id of pendingJobUninstallsRef.current) {
            if (isCustomInstalled(id, appProfileRef.current)) uninstallCustomAppRef.current(id);
        }
        pendingJobUninstallsRef.current.clear();
    }, []);
    const lastOpenAppRef                        = useRef<AppId | null>(null);
    const [battery,         setBattery]         = useState<number>(100);
    const [currentApp,      setCurrentApp]      = useState<AppId | null>(null);
    const [launchOrigin,    setLaunchOrigin]    = useState<{ x: number; y: number } | null>(null);
    const [launchExpand,    setLaunchExpand]    = useState<boolean>(false);
    const [isClosing,       setIsClosing]       = useState(false);
    const [recentApps,      setRecentApps]      = useState<AppId[]>([]);
    const [retained,        setRetained]        = useState<AppId[]>([]);
    const [foregroundKeys,  setForegroundKeys]  = useState<Record<string, number>>({});
    const [switcherOpen,    setSwitcherOpen]    = useState(false);
    const [switcherClosing, setSwitcherClosing] = useState(false);
    const [switcherReady,   setSwitcherReady]   = useState(false);
    const [landscape,       setLandscape]       = useState(false);
    const [installedApps,   setInstalledApps]   = useState<Set<string>>(new Set());
    const [savedLayout,     setSavedLayout]     = useState<SavedLayout | null>(null);
    const [appsReady,       setAppsReady]       = useState(!isFiveM);
    const [frameColor,      setFrameColor]      = useState<string>(DEFAULT_FRAME_COLOR);
    const downloadingIds = useDownloadingIds();

    useEffect(() => {
        const all = [...(view?.apps ?? []), ...customDefs.filter(c => !(view?.apps ?? []).some(a => a.id === c.id))];
        useInstalledAppsStore.getState().setApps(
            all.filter(a => !device.excludedApps.includes(a.id)
                && (a.base || installedApps.has(a.id) || downloadingIds.includes(a.id))),
        );
    }, [view, customDefs, installedApps, downloadingIds]);

    const downloadQueue = useRef<DownloadEntry[]>([]);
    const downloadTimer = useRef<number | undefined>(undefined);

    const noSim = useNoSim();
    const simEnabled = useSimStore(s => s.enabled);
    const [simProfileReady, setSimProfileReady] = useState(false);
    const noService = useNoService();
    const noServiceArea = useNoServiceArea();
    useEffect(() => {
        if (noSim) {
            setLocked(true);
            setCurrentApp(null);
            setSwitcherOpen(false);
            setSwitcherClosing(false);
            setCcOpen(false);
        }
    }, [noSim]);

    const [setup, setSetup] = useState<SetupSaved>(() => loadSetup());
    const serverSetupDone = useThemeStore(s => s.setupDone);
    const setupCompleted = isFiveM ? serverSetupDone === true : setup.completed;

    function handleSetupDone(result: SetupResult) {
        const next: SetupSaved = {
            completed:  true,
            language:   result.language,
            pin:        result.pin,
            faceUnlock: result.faceUnlock,
            theme:      result.theme,
            wallpaper:  result.wallpaper,
        };
        setSetup(next);
        saveSetup(next);
        useThemeStore.setState({ setupDone: true });
        if (isFiveM) void fetchNui('sd-phone:settings:setSetupDone').catch(() => {});
        setTheme(result.theme);
        setWallpaper(result.wallpaper, 'both');
        setSecurity(result.pin, result.faceUnlock);
        setLocked(false);
        setFinishingSetup(true);
        window.setTimeout(() => setFinishingSetup(false), 520);
    }

    useEffect(() => {
        if (switcherOpen && recentApps.length === 0) {
            setSwitcherOpen(false);
            setSwitcherClosing(false);
        }
    }, [recentApps, switcherOpen]);

    const resetProfileUi = useCallback(() => {
        try {
            window.localStorage.removeItem('sd-phone:mail:folderOrder');
            window.localStorage.removeItem('sd-phone:mail:activeAccount');
        } catch {}
        lastOpenAppRef.current = null;
        resetAuth();
        useMusicLibrary.getState().reset();
        useThemeStore.getState().resetProfileVisuals();
        useThemeStore.getState().hydrate();
        useLocaleStore.getState().hydrate();
        useNotifPrefsStore.getState().reset();
        void useNotifPrefsStore.getState().hydrate();
        resetContacts();
        resetAlarms();
        resetProfileCaches();
        setNotifs([]);
        setLockNotifs([]);
        setPeekNotif(null);
        useBadgeStore.getState().setServer({});
        if (isFiveM) void fetchNui<Record<string, number>>('sd-phone:badges:get').then(m => useBadgeStore.getState().setServer(m ?? {}));
        setLocked(true);
        setCurrentApp(null);
        setRecentApps([]);
        setRetained([]);
        setForegroundKeys({});
        setSwitcherOpen(false);
        setSwitcherClosing(false);
    }, []);

    const applySimProfile = useCallback((enabled?: boolean, hasSim?: boolean, num?: string, device?: boolean, profile?: string) => {
        const key = enabled
            ? (device ? (profile || null) : ((hasSim && num) || null))
            : null;
        let switched = false;
        const prevKey = lastSimNumberRef.current;
        if (key) {
            setSetupProfile(key);
            setSimProfileReady(true);
            if (prevKey && prevKey !== key) switched = true;
            lastSimNumberRef.current = key;
            if (!prevKey) {
                useThemeStore.getState().hydrate();
                const parked = lockNotifBankRef.current[key];
                delete lockNotifBankRef.current[key];
                if (parked && parked.length > 0) {
                    setLockNotifs(prev => [...prev, ...parked.filter(p => !prev.some(n => n.id === p.id))].slice(0, 5));
                }
            }
        }
        if (enabled) setSetup(loadSetup());
        if (switched) {
            if (prevKey) lockNotifBankRef.current[prevKey] = useNotificationStore.getState().lock;
            const banked = key ? lockNotifBankRef.current[key] : undefined;
            if (key) delete lockNotifBankRef.current[key];
            resetProfileUi();
            if (banked && banked.length > 0) setLockNotifs(banked);
        }
        useThemeStore.getState().applyWallpaperProfile(key);
    }, [resetProfileUi]);

    useNuiEvent('sd-phone:client:characterUnloaded', useCallback(() => {
        resetAlarms();
        resetContacts();
        resetProfileCaches();
    }, []));

    useNuiEvent('sd-phone:client:characterLoaded', useCallback(() => {
        appProfileReadyRef.current = false;
        resetAlarms();
        useThemeStore.getState().hydrate();
        useLocaleStore.getState().hydrate();
        void useNotifPrefsStore.getState().hydrate();
    }, []));

    useNuiEvent('sd-phone:open', useCallback((data) => {
        if (!data) return;
        appProfileRef.current = data.sim?.device ? data.sim.profile : undefined;
        downloadProfileRef.current = customAppsProfileFor(data.sim);
        useDownloadStore.getState().setProfile(downloadProfileRef.current);
        if (setCustomAppsProfile(customAppsProfileFor(data.sim))) customAppsProfileRevisionRef.current += 1;
        appProfileReadyRef.current = true;
        flushPendingJobUninstalls();
        registerRuntimeLocales(data.locales);
        useDirectionStore.getState().setForceLtr(data.forceLtr === true);
        if (data.locale) useLocaleStore.getState().applyServerDefault(data.locale);
        if (data.mailDomain) setMailDomain(data.mailDomain);
        if (data.number) setNumberFormat(data.number.formats, data.number.length, data.number.custom);
        setMusicSources(data.music);
        setCasinoGames(data.casino?.games);
        setBootScreenEnabled(data.bootScreen !== false);
        useWifiStore.getState().setConfigured(data.wifiConfigured === true);
        useBluetoothStore.getState().setConfigured(data.bluetoothConfigured === true);
        useSimStore.getState().apply(data.sim);
        applySimProfile(data.sim?.enabled, data.sim?.hasSim, data.sim?.number, data.sim?.device, data.sim?.profile);
        syncSimNumber(data.sim);
        const nextView: ViewState = {
            apps:          data.apps,
            dock:          data.dock,
            firstPageApps: typeof data.firstPageApps === 'number' ? data.firstPageApps : 12,
            wallpaperHome: data.wallpaper.home,
            wallpaperLock: data.wallpaper.lock,
            carrier:       data.carrier,
            signal:        data.signal,
            showWifi:      data.showWifi,
            use24h:        data.use24h,
            showDate:      data.showDate,
        };
        setView(nextView);
        lastViewRef.current = nextView;
        setCurrentApp(useThemeStore.getState().reopenLastApp ? lastOpenAppRef.current : null);
        setIsClosing(false);
        setLaunchOrigin(null);
        setSwitcherOpen(false);
        setSwitcherClosing(false);
        setSwitcherReady(false);
        setNotifs([]);
        if (data.installedApps) {
            setInstalledApps(withCustomInstalled(data.installedApps));
            setAppsReady(true);
        } else {
            if (!isFiveM) void listInstalledApps().then(ids => setInstalledApps(withCustomInstalled(ids)));
            setAppsReady(!isFiveM);
        }
        setSavedLayout(data.homeLayout ? parseLayout(data.homeLayout) : (data.sim?.enabled ? null : loadHomeLayout()));
        setLocked(data.locked);
        setBattery(data.battery);
        useBatteryStore.getState().setLevel(data.battery);
        if (data.frameColor) setFrameColor(data.frameColor);
        useThemeStore.getState().setPhoneLook(asDesign(data.phoneLook), data.shellFollowsPhone !== false);
        setLeaving(false);
        setEntering(true);
        if (isFiveM) void fetchNui<Record<string, number>>('sd-phone:badges:get').then(m => useBadgeStore.getState().setServer(m ?? {}));
        if (isFiveM) void fetchNui<{ on: boolean }>('sd-phone:flashlight:state').then(r => setFlashlightOn(!!r?.on));
        useCustomAppsStore.getState().hydrate();
    }, [flushPendingJobUninstalls]));

    useNuiEvent('sd-phone:apps', useCallback((data) => {
        if (!data) return;
        if (appProfileRef.current && data.profile !== appProfileRef.current) return;
        setInstalledApps(withCustomInstalled(data.installedApps ?? []));
        setSavedLayout(data.homeLayout ? parseLayout(data.homeLayout) : null);
        setAppsReady(true);
    }, []));

    useNuiEvent('sd-phone:simState', useCallback((data) => {
        if (data) {
            const profileChanged = setCustomAppsProfile(customAppsProfileFor(data));
            appProfileRef.current = data.device ? data.profile : undefined;
            downloadProfileRef.current = customAppsProfileFor(data);
            useDownloadStore.getState().setProfile(downloadProfileRef.current);
            appProfileReadyRef.current = true;
            flushPendingJobUninstalls();
            if (profileChanged) {
                const revision = ++customAppsProfileRevisionRef.current;
                setInstalledApps(new Set());
                setAppsReady(false);
                void listInstalledApps().then(ids => {
                    if (revision === customAppsProfileRevisionRef.current) {
                        setInstalledApps(withCustomInstalled(ids));
                        setAppsReady(true);
                    }
                }).catch(() => {});
            }
        }
        useSimStore.getState().apply(data);
        applySimProfile(data?.enabled, data?.hasSim, data?.number, data?.device, data?.profile);
        syncSimNumber(data);
    }, [applySimProfile, flushPendingJobUninstalls]));

    useNuiEvent('sd-phone:profileReset', useCallback(() => {
        appProfileReadyRef.current = false;
        resetProfileUi();
    }, [resetProfileUi]));

    useNuiEvent('sd-phone:close', useCallback(() => {
        setLeaving(true);
    }, []));

    useNuiEvent('sd-phone:frameColor', useCallback((data) => {
        if (data?.color) setFrameColor(data.color);
    }, []));

    useNuiEvent('sd-phone:phoneLook', useCallback((data) => {
        if (data?.look) useThemeStore.getState().setPhoneLook(asDesign(data.look));
    }, []));

    useNuiEvent('sd-phone:fold', useCallback((data) => {
        const fold = useFoldStore.getState();
        if (data?.restore === true) {
            fold.applyShell(
                data.foldable !== false,
                typeof data.openW === 'number' ? data.openW : fold.openW,
                data.open === true,
            );
            return;
        }
        if (typeof data?.openW === 'number') fold.applyShell(data.foldable !== false, data.openW);
        requestFold(typeof data?.open === 'boolean' ? data.open : undefined);
    }, []));

    useNuiEvent('sd-phone:music:receive', useCallback((data) => {
        if (!data) return;
        const lib = useMusicLibrary.getState();
        if (data.kind === 'track' && data.track) lib.addReceivedTracks([data.track]);
        else if (data.kind === 'playlist' && Array.isArray(data.tracks)) {
            lib.addReceivedPlaylist(data.name ?? t('music.sharedPlaylist', 'Shared Playlist'), data.tracks);
        }
    }, []));

    useNuiEvent('sd-phone:voice:signalIn', useCallback((data) => {
        void voiceHub.handleIncoming(data);
    }, []));

    useNuiEvent('sd-phone:voice:talkingState', useCallback((data) => {
        setLocalTalking(!!data?.on);
    }, []));

    useNuiEvent('sd-phone:wipe', useCallback(() => {
        try { localStorage.clear(); } catch {}
        window.location.reload();
    }, []));

    const [radioIsland, setRadioIsland] = useState({ on: false, standby: false, freq: 0, onAir: false });
    useNuiEvent('sd-phone:radio:status', useCallback((d) => {
        setRadioIsland(s => ({
            on:      !!d.on,
            standby: !!d.standby && !d.on,
            freq:    d.freq,
            onAir:   d.on ? s.onAir : false,
        }));
    }, []));
    useNuiEvent('sd-phone:radio:onair', useCallback((d) => {
        setRadioIsland(s => ({ ...s, onAir: !!d.active }));
    }, []));

    const foreground = useCallback((id: AppId, origin: { x: number; y: number }, expand = false) => {
        void preloadApp(id);
        setIsClosing(false);
        setLaunchOrigin(origin);
        setLaunchExpand(expand);
        setCurrentApp(id);
        setForegroundKeys(m => ({ ...m, [id]: (m[id] ?? 0) + 1 }));
        setRecentApps(prev => [id, ...prev.filter(x => x !== id)].slice(0, RECENTS_CAP));
        if (isPreviewApp(id)) {
            setRetained(prev => [id, ...prev.filter(x => x !== id)].slice(0, RETAIN_CAP));
        }
        useBadgeStore.getState().clear(id);
    }, []);

    const clearDeck = useCallback(() => {
        setRetained([]);
        setForegroundKeys({});
    }, []);

    const launchApp = useCallback((app: AppDef, origin: { x: number; y: number }) => {
        void fetchNui('sd-phone:openApp', { id: app.id, route: app.route });
        const id = asAppId(app.id);
        if (id) foreground(id, origin);
    }, [foreground]);

    const handleCloseApp = useCallback(() => {
        setIsClosing(true);
    }, []);

    const closePhone = useCallback(() => {
        void fetchNui('sd-phone:close');
        setLeaving(true);
    }, []);

    const handleAnimEnd = useCallback(() => {
        setCurrentApp(null);
        setIsClosing(false);
        setLaunchOrigin(null);
    }, []);

    const handleShowSwitcher = useCallback(() => {
        setSwitcherReady(false);
        setSwitcherOpen(prev => (prev ? prev : true));
    }, []);

    const handleSwitcherDismiss  = useCallback(() => setSwitcherClosing(true), []);

    const handleSplitApp = useCallback((id: string) => {
        useSplitStore.getState().open(id);
        setSwitcherClosing(true);
    }, []);

    const escapeLadder = useCallback(() => {
        if (switcherOpen)            { setSwitcherClosing(true); return; }
        if (currentApp && !isClosing) { handleCloseApp();        return; }
        void fetchNui('sd-phone:close');
        setLeaving(true);
    }, [switcherOpen, currentApp, isClosing, handleCloseApp]);

    useNuiEvent('sd-phone:escape', escapeLadder);

    const handleSwitcherReady    = useCallback(() => setSwitcherReady(true), []);
    const handleSwitcherDone     = useCallback(() => {
        if (!switcherClosing) return;
        setSwitcherOpen(false);
        setSwitcherClosing(false);
        setSwitcherReady(false);
    }, [switcherClosing]);

    const applyNotifLink = useCallback((link?: Record<string, unknown>) => {
        if (!link) return;
        for (const [k, v] of Object.entries(link)) seedSessionState(k, v);

        const mail = link.mail as { folder?: string; msgId?: string; accountId?: string } | undefined;
        if (mail?.msgId) {
            requestOpenMail({ message: { folder: mail.folder ?? 'inbox', msgId: mail.msgId, accountId: mail.accountId } });
        }
    }, []);

    const switcherOpenRef = useRef(switcherOpen);
    switcherOpenRef.current = switcherOpen;
    const handleOpenFromSwitcher = useCallback((id: AppId, origin: { x: number; y: number }) => {
        const fromSwitcher = switcherOpenRef.current;
        setSwitcherOpen(false);
        setSwitcherClosing(false);
        setSwitcherReady(false);
        foreground(id, origin, fromSwitcher);
    }, [foreground]);

    const openAppById = useCallback((id: string | null | undefined, origin: { x: number; y: number }) => {
        const app = asAppId(id);
        if (!app) return;
        const def = view?.apps.find(a => a.id === app) ?? customDefs.find(c => c.id === app);
        if (def && !def.base && !installedApps.has(app)) {
            const store = asAppId('appstore');
            if (store) handleOpenFromSwitcher(store, origin);
            return;
        }
        handleOpenFromSwitcher(app, origin);
    }, [handleOpenFromSwitcher, view, customDefs, installedApps]);

    const openAppByIdRef = useRef(openAppById);
    openAppByIdRef.current = openAppById;
    const openAppCentered = useCallback((id: string) => openAppByIdRef.current(id, { x: 0.5, y: 0.5 }), []);

    const unfolded = useFoldOpen();
    const splitRightId = useSplitId();
    const splitSide = useSplitSide();
    const splitId = (unfolded && splitRightId && splitRightId !== currentApp ? splitRightId : null) as AppId | null;

    const deckIds = useMemo<AppId[]>(() => {
        const ids: AppId[] = [];
        if (currentApp) ids.push(currentApp);
        if (splitId && !ids.includes(splitId)) ids.push(splitId);
        for (const id of retained) if (!ids.includes(id)) ids.push(id);
        return ids;
    }, [currentApp, splitId, retained]);

    const musicOpenSignal = useMusicOpenSignal();
    useEffect(() => {
        if (musicOpenSignal === 0) return;
        setLocked(false);
        handleOpenFromSwitcher('music', { x: 0.5, y: 0.08 });
        // eslint-disable-next-line react-hooks/exhaustive-deps
    }, [musicOpenSignal]);

    useEffect(() => onOpenMaps(() => {
        setLocked(false);
        handleOpenFromSwitcher('maps', { x: 0.5, y: 0.5 });
    }), [handleOpenFromSwitcher]);

    useEffect(() => onOpenMessages(() => {
        setLocked(false);
        handleOpenFromSwitcher('messages', { x: 0.5, y: 0.5 });
    }), [handleOpenFromSwitcher]);

    useEffect(() => onOpenMail(() => {
        setLocked(false);
        handleOpenFromSwitcher('mail', { x: 0.5, y: 0.5 });
    }), [handleOpenFromSwitcher]);

    useEffect(() => onOpenAt(app => {
        setLocked(false);
        handleOpenFromSwitcher(app as AppId, { x: 0.5, y: 0.5 });
    }), [handleOpenFromSwitcher]);

    const handleRemoveFromRecents = useCallback((id: string) => {
        setRecentApps(prev => prev.filter(x => x !== id));
        setRetained(prev => prev.filter(x => x !== id));
        setForegroundKeys(m => { const n = { ...m }; delete n[id]; return n; });
        setCurrentApp(prev => {
            if (prev === id) {
                setIsClosing(false);
                setLaunchOrigin(null);
                return null;
            }
            return prev;
        });
    }, []);

    const knownCustomIds = useRef<Set<string>>(new Set());
    useEffect(() => {
        const live = new Set(customApps.map(a => a.id));
        for (const id of knownCustomIds.current) {
            if (!live.has(id)) handleRemoveFromRecents(id);
        }
        knownCustomIds.current = live;
    }, [customApps, handleRemoveFromRecents]);

    const handleRemoveAll = useCallback(() => {
        setRecentApps([]);
        setCurrentApp(null);
        setIsClosing(false);
        setLaunchOrigin(null);
        setSwitcherOpen(false);
        setSwitcherClosing(false);
        setSwitcherReady(false);
        clearDeck();
    }, [clearDeck]);

    useNuiEvent('sd-phone:client:characterLoaded', handleRemoveAll);

    const finishInstall = useCallback((entry: DownloadEntry) => {
        const { id, profile, downloadProfile } = entry;
        const active = downloadProfile === downloadProfileRef.current;
        if (isCustomApp(id)) {
            setCustomInstalled(id, true, downloadProfile);
            if (active) {
                setInstalledApps(prev => new Set(prev).add(id));
                void fetchNui('customApps/lifecycle', { id, action: 'install' });
            }
            return;
        }
        if (!profile && !active) return;
        if (active) setInstalledApps(prev => new Set(prev).add(id));
        const stillActive = () => downloadProfile === downloadProfileRef.current;
        void installApp(id, profile).then(ids => {
            if (stillActive()) setInstalledApps(withCustomInstalled(ids));
        }).catch(() => {
            if (stillActive()) void listInstalledApps().then(ids => setInstalledApps(withCustomInstalled(ids)));
        });
    }, []);
    const pumpDownloads = useCallback(function pump() {
        const entry = downloadQueue.current[0];
        if (entry === undefined) { downloadTimer.current = undefined; return; }
        const { id, downloadProfile } = entry;
        useDownloadStore.getState().start(id, false, downloadProfile);
        const DURATION = 4000;
        const start = performance.now();
        const step = () => {
            const p = Math.min(1, (performance.now() - start) / DURATION);
            useDownloadStore.getState().setProgress(id, p, downloadProfile);
            if (p >= 1) {
                clearInterval(downloadTimer.current);
                downloadTimer.current = undefined;
                finishInstall(entry);
                useDownloadStore.getState().remove(id, downloadProfile);
                downloadQueue.current = downloadQueue.current.slice(1);
                pump();
            }
        };
        downloadTimer.current = window.setInterval(step, 50);
    }, [finishInstall]);
    const startDownload = useCallback((id: string) => {
        const downloadProfile = downloadProfileRef.current;
        if (downloadQueue.current.some(entry => entry.id === id && entry.downloadProfile === downloadProfile)) return;
        const wasIdle = downloadQueue.current.length === 0;
        downloadQueue.current = [...downloadQueue.current, { id, profile: appProfileRef.current, downloadProfile }];
        useDownloadStore.getState().start(id, !wasIdle, downloadProfile);
        if (wasIdle) pumpDownloads();
    }, [pumpDownloads]);
    const handleUninstallApp = useCallback((id: string, forceCustom = false) => {
        const revision = customAppsProfileRevisionRef.current;
        const profile = appProfileRef.current;
        setInstalledApps(prev => { const n = new Set(prev); n.delete(id); return n; });
        setRetained(prev => prev.filter(x => x !== id));
        setRecentApps(prev => prev.filter(x => x !== id));
        setForegroundKeys(m => { const n = { ...m }; delete n[id]; return n; });
        if (forceCustom || isCustomApp(id)) { setCustomInstalled(id, false, profile); void fetchNui('customApps/lifecycle', { id, action: 'uninstall' }); }
        else void uninstallApp(id, profile).then(ids => {
            if (revision === customAppsProfileRevisionRef.current) setInstalledApps(withCustomInstalled(ids));
        }).catch(() => {
            if (revision === customAppsProfileRevisionRef.current) {
                void listInstalledApps().then(ids => setInstalledApps(withCustomInstalled(ids)));
            }
        });
    }, []);
    uninstallCustomAppRef.current = (id) => handleUninstallApp(id, true);
    // Queued, never applied on arrival: on a character switch the job moves before the phone hears
    // about the new character, so applying it now could take the app off the previous character.
    // The next SIM push or phone open says whose apps are showing and flushes the queue into those.
    // A job-gated app is hidden the moment the job goes, so waiting for that costs nothing visible.
    useNuiEvent('customApps:uninstall', useCallback((data) => {
        if (typeof data?.id !== 'string') return;
        pendingJobUninstallsRef.current.add(data.id);
    }, []));
    const handleSaveLayout = useCallback((layout: SavedLayout) => {
        saveHomeLayout(layout, appProfileRef.current);
    }, []);

    const homeLayout = useMemo(() => {
        if (!savedLayout) return null;
        const saved = gridFor(savedLayout.density ?? 'default');
        const from = savedLayout.rows ? { ...saved, rows: savedLayout.rows } : saved;
        return refitLayout(savedLayout, from, gridForDock(homeDensity, dockStyle === 'hidden'), homeDensity);
    }, [savedLayout, homeDensity, dockStyle]);

    const applyLandscape = useCallback((v: boolean) => {
        setLandscape(v && !useThemeStore.getState().rotationLock);
    }, []);

    useEffect(() => {
        if (rotationLock) setLandscape(false);
    }, [rotationLock]);

    const viewAppsSeen = useRef<AppDef[] | null>(null);
    const deckViewApps = useRef<AppDef[]>([]);
    if (view && view.apps !== viewAppsSeen.current) {
        viewAppsSeen.current = view.apps;
        if (!sameContent(deckViewApps.current, view.apps)) deckViewApps.current = view.apps;
    }
    const deckInstalledRef = useRef(installedApps);
    if (installedApps !== deckInstalledRef.current && !sameSet(deckInstalledRef.current, installedApps)) {
        deckInstalledRef.current = installedApps;
    }
    const deckApps = deckViewApps.current;
    const deckInstalled = deckInstalledRef.current;
    const deckAllApps = useMemo(
        () => [...deckApps, ...customDefs].filter(a => !device.excludedApps.includes(a.id)),
        [deckApps, customDefs],
    );
    const deckCtx = useMemo<DeckAppCtx>(() => ({
        onClose:           handleCloseApp,
        allApps:           deckAllApps,
        installedApps:     deckInstalled,
        onInstall:         startDownload,
        onOpenApp:         openAppCentered,
        onLandscapeChange: applyLandscape,
    }), [handleCloseApp, deckAllApps, deckInstalled, startDownload, openAppCentered, applyLandscape]);

    useEffect(() => () => {
        if (downloadTimer.current !== undefined) clearInterval(downloadTimer.current);
    }, []);

    useNuiEvent('sd-phone:battery', useCallback((pct) => {
        if (typeof pct === 'number') { setBattery(pct); useBatteryStore.getState().setLevel(pct); }
    }, []));

    useNuiEvent('sd-phone:service', useCallback((data) => {
        useServiceStore.getState().apply(data);
    }, []));

    useNuiEvent('sd-phone:wifi', useCallback((data) => {
        useWifiStore.getState().apply(data);
    }, []));

    useNuiEvent('sd-phone:weather', useCallback((data) => {
        useWidgetData.getState().setWeather(data ?? null);
    }, []));

    const refreshWallet = useCallback(() => {
        void import('@/apps/banking/bankingApi')
            .then(m => m.fetchOverview())
            .then(o => useWidgetData.getState().setWallet(o.balance, o.cash, o.transactions))
            .catch(() => {});
    }, []);
    useNuiEvent('sd-phone:bank:received', refreshWallet);
    useNuiEvent('sd-phone:bank:txAdded', refreshWallet);

    useNuiEvent('sd-phone:health', useCallback((data) => {
        useWidgetData.getState().setHealth(data ?? null);
    }, []));

    const homeVisible = !!view && !locked && !currentApp;
    useEffect(() => {
        if (!homeVisible) return;
        refreshWallet();
        void import('@/apps/garages/garagesApi')
            .then(m => m.fetchVehicles())
            .then(v => useWidgetData.getState().setVehicles(v))
            .catch(() => {});
        void import('@/apps/stocks/stocksApi')
            .then(m => m.fetchMarket())
            .then(mk => useWidgetData.getState().setAssets(mk.assets))
            .catch(() => {});
        void import('@/apps/weazelnews/weazelnewsApi')
            .then(m => m.weazelFeed())
            .then(f => useWidgetData.getState().setNews(f.articles, f.ticker))
            .catch(() => {});
    }, [homeVisible, refreshWallet]);

    useNuiEvent('sd-phone:stocks:prices', useCallback((data) => {
        if (data?.assets) useWidgetData.getState().setPrices(data.assets);
    }, []));

    useNuiEvent('sd-phone:session', useCallback((data) => {
        if (data && typeof data.startMs === 'number') useSessionStore.getState().setStartMs(data.startMs);
    }, []));

    const [ncOpen, setNcOpen] = useState(false);
    const [ncClosing, setNcClosing] = useState(false);
    const ncCloseTimer = useRef<number | undefined>(undefined);
    const closeNc = useCallback(() => {
        setNcOpen(false);
        setNcClosing(true);
        window.clearTimeout(ncCloseTimer.current);
        ncCloseTimer.current = window.setTimeout(() => setNcClosing(false), 360);
    }, []);
    const lockNotifBankRef = useRef<Record<string, NotificationItem[]>>({});
    const [peek, setPeek] = useState<'in' | 'out' | null>(null);
    const [peekNotif, setPeekNotif] = useState<NotificationItem | null>(null);
    const [peekColor, setPeekColor] = useState<string | null>(null);
    const peekTimer = useRef<number | undefined>(undefined);
    const callOngoing = useCallStore(s => s.phase !== null);
    const callIncoming = useCallStore(s => s.phase === 'incoming');
    const callerName = useCallStore(s => s.name);
    const callerNumber = useCallStore(s => s.number);

    useCallRing(device.calls);
    useNuiEvent('sd-phone:ring:nearby', useCallback((data) => {
        applyNearbyRings(data.rings ?? []);
    }, []));
    const callOngoingRef = useRef(callOngoing);
    callOngoingRef.current = callOngoing;
    const callPeekRef = useRef(false);
    const [ringingAlarm, setRingingAlarm] = useState<AlarmDef | null>(null);
    const ringingAlarmRef = useRef(ringingAlarm);
    ringingAlarmRef.current = ringingAlarm;
    const [ringingSince, setRingingSince] = useState(0);
    const lastViewRef  = useRef<ViewState | null>(null);
    const peekBars = useServiceBars(lastViewRef.current?.signal ?? 4);
    const liveBars = useServiceBars(view?.signal ?? 4);
    const wifiNetwork = useWifiConnected();
    const wifiConfigured = useWifiStore(s => s.configured);
    const wifiUsable  = !(airplaneMode || noSim || !ccWifi);
    const wifiBars = wifiUsable ? (wifiNetwork?.bars ?? null) : null;
    const phoneOpenRef = useRef(false);
    phoneOpenRef.current = !!view;
    const lockedRef = useRef(locked);
    lockedRef.current = locked;
    useNuiEvent('sd-phone:badges', useCallback((data) => {
        useBadgeStore.getState().setServer(data ?? {});
    }, []));
    useNuiEvent('sd-phone:badges:patch', useCallback((data) => {
        useBadgeStore.getState().patchServer(data ?? {});
    }, []));
    useEffect(() => {
        if (device.calls && currentApp === 'phone') void fetchNui('sd-phone:calls:seen');
    }, [currentApp]);
    const currentAppRef = useRef(currentApp);
    currentAppRef.current = currentApp;
    useNuiEvent('sd-phone:notification', useCallback((data) => {
        const target = data.appId ?? data.app;
        if (data.requireInstalledApp && (!target
            || !useInstalledAppsStore.getState().apps.some(app => app.id === target))) return;
        if (data.quietInApp && target && target === currentAppRef.current) return;
        const pref = target ? prefFor(target) : DEFAULT_PREF;
        if (!pref.enabled) return;
        const dnd = useThemeStore.getState().focus;
        const item: NotificationItem = {
            ...data,
            ...resolveNotifText(data),
            id: data.id ?? `n-${Date.now()}-${Math.random().toString(36).slice(2, 7)}`,
        };
        if (phoneOpenRef.current && !lockedRef.current && !dnd) {
            setNotifs(prev => [item, ...prev.filter(n => n.id !== item.id)].slice(0, 4));
        }
        if (!phoneOpenRef.current && !ringingAlarmRef.current && !dnd) {
            setPeekNotif(item);
            setPeekColor(data.otherPhone ? (data.phoneColor ?? null) : null);
            setPeek('in');
            if (peekTimer.current) window.clearTimeout(peekTimer.current);
            peekTimer.current = window.setTimeout(() => { if (!callOngoingRef.current) setPeek('out'); }, 4200);
        }
        if (pref.sounds && !dnd) {
            const tones = useThemeStore.getState();
            playOnce(
                resolveTone('notification', pref.tone ?? tones.notificationTone, tones.customNotificationTones).url,
                tones.ringtoneVol / 100,
            );
        }
        if (data.otherPhone) {
            const park = data.profileKey;
            if (park) {
                const bank = lockNotifBankRef.current;
                bank[park] = [item, ...(bank[park] ?? []).filter(n => n.id !== item.id)].slice(0, 5);
            }
            return;
        }
        setLockNotifs(prev => [item, ...prev.filter(n => n.id !== item.id)].slice(0, 5));
        const badgeTarget = asAppId(target);
        if (badgeTarget && badgeTarget !== currentAppRef.current && !SERVER_BADGE_APPS.has(badgeTarget)) {
            useBadgeStore.getState().bump(badgeTarget);
        }
    }, []));
    const removeNotif = useCallback((id: string) => setNotifs(prev => prev.filter(n => n.id !== id)), []);
    const toggleFlashlight = useCallback(() => {
        setFlashlightOn(prev => !prev);
        void fetchNui<{ on: boolean }>('sd-phone:flashlight:toggle').then(r => {
            if (r && typeof r.on === 'boolean') setFlashlightOn(r.on);
        });
    }, []);
    const openCameraFromLock = useCallback(() => {
        setLocked(false);
        handleOpenFromSwitcher('camera', { x: 0.5, y: 0.92 });
    }, [handleOpenFromSwitcher]);
    const launchPendingApp = useCallback(() => {
        setLocked(false);
        const id = pendingCcApp.current;
        const link = pendingLaunchLink.current;
        pendingCcApp.current = null;
        pendingLaunchLink.current = undefined;
        applyNotifLink(link);
        openAppById(id, { x: 0.5, y: 0.5 });
    }, [openAppById, applyNotifLink]);
    const openLockNotif = useCallback((item: NotificationItem) => {
        setLockNotifs(prev => prev.filter(n => n.id !== item.id));
        setLocked(false);
        const target = item.appId ?? item.app;
        if (target) { applyNotifLink(item.link); openAppById(target, { x: 0.5, y: 0.4 }); }
    }, [openAppById, applyNotifLink]);
    const dismissLockNotif = useCallback((id: string) => {
        setLockNotifs(prev => prev.filter(n => n.id !== id));
    }, []);
    useNuiEvent('sd-phone:launchApp', useCallback((data) => {
        const id = asAppId(data?.id);
        if (!id || !setupCompleted) return;
        if (lockedRef.current) {
            pendingCcApp.current = id;
            pendingLaunchLink.current = data.link;
            setLaunchTrigger(n => n + 1);
        } else {
            applyNotifLink(data.link);
            openAppById(id, { x: 0.5, y: 0.5 });
        }
    }, [setupCompleted, applyNotifLink, openAppById]));
    useEffect(() => {
        if (peek !== 'out') return;
        const t = window.setTimeout(() => setPeek(null), 440);
        return () => window.clearTimeout(t);
    }, [peek]);
    useEffect(() => {
        if (view) { setPeek(null); setPeekNotif(null); setPeekColor(null); if (peekTimer.current) window.clearTimeout(peekTimer.current); }
    }, [view]);
    useEffect(() => {
        if (view) return;
        if (callOngoing) {
            callPeekRef.current = true;
            if (peekTimer.current) window.clearTimeout(peekTimer.current);
            setPeek('in');
        } else if (callPeekRef.current) {
            callPeekRef.current = false;
            setPeek(p => (p === 'in' ? 'out' : p));
        }
    }, [callOngoing, view]);

    useEffect(() => { hydrateAlarms(); }, []);
    const phoneOpen = !!view;
    useEffect(() => { if (phoneOpen) hydrateAlarms(true); }, [phoneOpen]);
    const hasRetained = retained.length > 0;
    useEffect(() => {
        if (phoneOpen || !hasRetained) return;
        let timer = 0;
        const release = () => {
            if (deckHeld()) { timer = window.setTimeout(release, RETAIN_IDLE_MS); return; }
            clearDeck();
        };
        timer = window.setTimeout(release, RETAIN_IDLE_MS);
        return () => window.clearTimeout(timer);
    }, [phoneOpen, hasRetained, clearDeck]);
    useAutoContrast(
        phoneOpen && !locked && setupCompleted && currentApp !== 'camera',
        `${currentApp ?? ''}|${theme}|${locked}`,
    );

    const fireAlarm = useCallback((a: AlarmDef) => {
        if (ringingAlarmRef.current) return;
        setRingingAlarm(a);
        setRingingSince(Date.now());
    }, []);

    const snoozeTimerRef = useRef<number | null>(null);

    const dismissAlarm = useCallback((keep: boolean) => {
        const a = ringingAlarmRef.current;
        setRingingAlarm(null);
        setPeek(null);
        setPeekNotif(null);
        if (peekTimer.current) window.clearTimeout(peekTimer.current);
        if (snoozeTimerRef.current) { window.clearTimeout(snoozeTimerRef.current); snoozeTimerRef.current = null; }
        if (!keep && a && a.id !== ALARM_TEST_ID && !isRepeating(a)) disableAlarm(a.id);
    }, []);

    const snoozeAlarm = useCallback(() => {
        const a = ringingAlarmRef.current;
        setRingingAlarm(null);
        setPeek(null);
        setPeekNotif(null);
        if (peekTimer.current) window.clearTimeout(peekTimer.current);
        if (!a) return;
        const secs = a.snoozeSecs && a.snoozeSecs > 0 ? a.snoozeSecs : 60;
        if (snoozeTimerRef.current) window.clearTimeout(snoozeTimerRef.current);
        snoozeTimerRef.current = window.setTimeout(() => fireAlarm(a), secs * 1000);
    }, [fireAlarm]);

    useEffect(() => {
        if (!ringingAlarm || ringingAlarm.sound === false) return;
        const tones = useThemeStore.getState();
        // resolveTone, like the call ringtone, so a custom or YouTube tone plays instead of
        // silently falling back to the default.
        return startRingtone(
            resolveTone('ringtone', tones.ringtone, tones.customRingtones).url,
            Math.max(0, Math.min(1, tones.ringtoneVol / 100)),
        );
    }, [ringingAlarm]);

    // An alarm stops on its own after a while, as a real phone's does. Its Stop/Snooze buttons live
    // in the open phone only, and a player who cannot open it (dead, downed, cuffed, no phone item)
    // used to have it loop for as long as that lasted.
    useEffect(() => {
        if (!ringingAlarm) return;
        const id = window.setTimeout(() => {
            if (ringingAlarmRef.current === ringingAlarm) dismissAlarm(false);
        }, ALARM_RING_MAX_MS);
        return () => window.clearTimeout(id);
    }, [ringingAlarm, dismissAlarm]);

    // A character or SIM switch: whatever was ringing or snoozed belonged to the previous owner.
    useEffect(() => onAlarmsReset(() => {
        if (snoozeTimerRef.current) { window.clearTimeout(snoozeTimerRef.current); snoozeTimerRef.current = null; }
        lastFiredRef.current = {};
        if (ringingAlarmRef.current) {
            setRingingAlarm(null);
            setPeek(null);
        }
    }), []);

    useEffect(() => {
        if (ringingAlarm && !phoneOpen) {
            if (peekTimer.current) window.clearTimeout(peekTimer.current);
            setPeek('in');
        }
    }, [ringingAlarm, phoneOpen]);

    const COOLDOWN_MS = 60_000;
    const lastFiredRef = useRef<Record<string, number>>({});
    // Alarms follow the clock the phone shows: with "game time" on they are set against the game
    // clock, so ringing them at the PC's time had them go off at a moment the screen never showed.
    const gameTime = useThemeStore(s => s.gameTime);
    const { alarms: armedList } = useAlarms();
    const armed = armedList.some(a => a.enabled);
    useEffect(() => {
        const check = (h: number, m: number) => {
            if (ringingAlarmRef.current) return;
            const ms = Date.now();
            const due = alarmsSnapshot().find(a =>
                a.enabled && a.hour === h && a.minute === m && ms - (lastFiredRef.current[a.id] ?? 0) > COOLDOWN_MS);
            if (due) { lastFiredRef.current[due.id] = ms; fireAlarm(due); }
        };
        if (gameTime) {
            // A game minute lasts about two real seconds, so a poll would skip most of them: each
            // pushed minute is checked as it arrives instead.
            const now = useGameClockStore.getState().clock;
            if (now) check(now.hour, now.minute);
            return useGameClockStore.subscribe((s, prev) => {
                const c = s.clock;
                if (c && (c.hour !== prev.clock?.hour || c.minute !== prev.clock?.minute)) check(c.hour, c.minute);
            });
        }
        const tick = () => { const now = new Date(); check(now.getHours(), now.getMinutes()); };
        const id = window.setInterval(tick, 5000);
        return () => window.clearInterval(id);
    }, [fireAlarm, gameTime]);
    // The client only samples the game clock while the phone is up; an armed game-time alarm asks
    // it to keep doing so with the phone away.
    useEffect(() => {
        if (!isFiveM) return;
        void fetchNui('sd-phone:gameClock:watch', { on: gameTime && armed }).catch(() => {});
    }, [gameTime, armed]);

    useEffect(() => onTestAlarm(() => {
        fireAlarm({ id: ALARM_TEST_ID, hour: 0, minute: 0, label: 'Test Alarm', days: '', enabled: true });
    }), [fireAlarm]);

    const { status: timerStatus, endsAt: timerEndsAt } = useTimer();
    const onTimerComplete = useCallback(() => {
        tmFinish();
        if (currentAppRef.current === 'clock') {
            const tones = useThemeStore.getState();
            playOnce(resolveTone('notification', tones.notificationTone, tones.customNotificationTones).url, tones.ringtoneVol / 100);
        } else {
            window.postMessage({ action: 'sd-phone:notification', data: { app: 'clock', appId: 'clock', title: t('clock.timer', 'Timer'), body: t('clock.timerDoneBody', 'Your timer has been completed') } }, '*');
        }
    }, []);
    useEffect(() => {
        if (timerStatus !== 'running') return;
        const delay = timerEndsAt - Date.now();
        if (delay <= 0) { onTimerComplete(); return; }
        const id = window.setTimeout(onTimerComplete, delay);
        return () => window.clearTimeout(id);
    }, [timerStatus, timerEndsAt, onTimerComplete]);

    const [airshare, setAirshare] = useState<AirShareRequest[]>([]);
    useNuiEvent('sd-phone:airshare', useCallback((data) => {
        setAirshare(prev => (prev.some(r => r.id === data.id) ? prev : [...prev, data]));
    }, []));
    useNuiEvent('sd-phone:airshare:closed', useCallback((data) => {
        setAirshare(prev => prev.filter(r => r.id !== data.id));
    }, []));
    const respondAirshare = useCallback((id: string, accept: boolean) => {
        void fetchNui('sd-phone:airshare:respond', { id, accept });
        setAirshare(prev => prev.filter(r => r.id !== id));
    }, []);

    const [signReqs, setSignReqs] = useState<SignRequestData[]>([]);
    useNuiEvent('sd-phone:documents:signRequest', useCallback((data) => {
        setSignReqs(prev => (prev.some(r => r.requestId === data.requestId) ? prev : [...prev, data]));
    }, []));

    const addShownId  = useIdStore(s => s.add);
    const markIdSeen  = useIdStore(s => s.markSeen);
    const shownIdKey  = useIdStore(s => s.unseen);
    const shownIds    = useIdStore(s => s.received);
    const shownIdCard = shownIdKey ? shownIds.find(r => r.id === shownIdKey) ?? null : null;
    useNuiEvent('sd-phone:id:received', useCallback((data) => {
        if (data && data.card) addShownId(data);
    }, [addShownId]));

    const warmedImages = useRef<Map<string, HTMLImageElement>>(new Map());
    const warmImage = useCallback((src: string) => {
        if (!src || warmedImages.current.has(src)) return;
        const img = new Image();
        img.src = src;
        void img.decode?.().catch(() => {});
        warmedImages.current.set(src, img);
    }, []);

    useEffect(() => {
        warmImage(resolveWallpaper(wallpaperLock || PEEK_FALLBACK_WALL));
        if (wallpaperHome) warmImage(resolveWallpaper(wallpaperHome));
    }, [wallpaperLock, wallpaperHome, warmImage]);

    useEffect(() => {
        if (!entering) return;
        const t = window.setTimeout(() => setEntering(false), 560);
        return () => window.clearTimeout(t);
    }, [entering]);

    useEffect(() => {
        if (!leaving) return;
        const t = window.setTimeout(() => {
            lastOpenAppRef.current = currentAppRef.current;
            setView(null);
            setLeaving(false);
            setEntering(false);
            setCurrentApp(null);
            setIsClosing(false);
            setLaunchOrigin(null);
            setSwitcherOpen(false);
            setSwitcherClosing(false);
            setSwitcherReady(false);
        }, 440);
        return () => window.clearTimeout(t);
    }, [leaving]);

    useEffect(() => {
        if (locked) setSwitcherReady(false);
    }, [locked]);

    useEffect(() => {
        if (isFiveM) return;
        let cancel: (() => void) | undefined;
        void import('@/core/dev').then(mod => { cancel = mod.devInjectMockData(); });
        return () => cancel?.();
    }, []);

    const preloadArmed = useRef(false);
    const preloadPick = useRef<() => string[]>(() => []);
    preloadPick.current = () => {
        if (!view) return [];
        const usable = new Set(view.apps.filter(a => a.base || installedApps.has(a.id)).map(a => a.id));
        return [...(savedLayout?.dock ?? view.dock), ...recentApps].filter(id => usable.has(id));
    };
    useEffect(() => {
        if (!view || preloadArmed.current) return;
        preloadArmed.current = true;
        const t = window.setTimeout(() => preloadApps(preloadPick.current()), 1500);
        return () => window.clearTimeout(t);
    }, [view]);

    useEffect(() => {
        setPreloadPaused(true);
        const t = window.setTimeout(() => setPreloadPaused(false), 600);
        return () => window.clearTimeout(t);
    }, [currentApp]);

    useEffect(() => {
        if (isFiveM) return;
        (window as unknown as { __sdShoot?: unknown }).__sdShoot = {
            open: (id: string) => { setLocked(false); openAppById(id, { x: 0.5, y: 0.5 }); },
            squareScreen: () => {
                const el = document.querySelector('[data-phone-screen]') as HTMLElement | null;
                if (!el) return;
                el.style.borderRadius = '0';
                el.style.clipPath = 'none';
                el.style.setProperty('-webkit-clip-path', 'none');
                el.style.maskImage = 'none';
                el.style.setProperty('-webkit-mask-image', 'none');
            },
        };
    }, [openAppById]);

    useEffect(() => {
        function onKey(e: KeyboardEvent) {
            const tgt = e.target as HTMLElement | null;
            const typing = isKeyboardCaptured() || (!!tgt && (
                tgt.tagName === 'INPUT'
                || tgt.tagName === 'TEXTAREA'
                || tgt.isContentEditable
            ));

            if (e.key === 'Escape') {
                escapeLadder();
                return;
            }
            if ((e.key === 'l' || e.key === 'L') && !locked && !typing) {
                setLocked(true);
                setCurrentApp(null);
                setIsClosing(false);
                setLaunchOrigin(null);
                setSwitcherOpen(false);
                setSwitcherClosing(false);
            }
        }
        window.addEventListener('keydown', onKey);
        return () => window.removeEventListener('keydown', onKey);
    }, [locked, escapeLadder]);

    useEffect(() => {
        if (!isFiveM) return;
        const isNumeric = (el: EventTarget | null) => {
            const t = el as HTMLInputElement | null;
            return !!t && t.tagName === 'INPUT'
                && (['numeric', 'tel', 'decimal'].includes(t.inputMode) || ['number', 'tel'].includes(t.type));
        };
        const onFocus = (e: FocusEvent) => { if (isTextEntry(e.target)) void fetchNui('sd-phone:typing', { typing: true, numeric: isNumeric(e.target) }); };
        const onBlur  = (e: FocusEvent) => { if (isTextEntry(e.target)) void fetchNui('sd-phone:typing', { typing: false }); };
        document.addEventListener('focusin', onFocus);
        document.addEventListener('focusout', onBlur);
        return () => {
            document.removeEventListener('focusin', onFocus);
            document.removeEventListener('focusout', onBlur);
        };
    }, []);

    useEffect(() => {
        if (!isFiveM) return;
        function blockSpace(e: KeyboardEvent) {
            if (e.key !== ' ' && e.code !== 'Space') return;
            if (isTextEntry(e.target)) return;
            e.preventDefault();
        }
        window.addEventListener('keydown', blockSpace, true);
        return () => window.removeEventListener('keydown', blockSpace, true);
    }, []);

    useEffect(() => {
        function onWheel(e: WheelEvent) {
            if (e.defaultPrevented || e.ctrlKey) return;
            const delta = shiftWheelDelta(e) || wheelDelta(e);
            if (!delta) return;
            const scroller = verticalScrollerFor(e.target instanceof Element ? e.target : null, document.body);
            if (!scroller) return;
            e.preventDefault();
            smoothScrollBy(scroller, delta);
        }
        window.addEventListener('wheel', onWheel, { passive: false });
        return () => {
            window.removeEventListener('wheel', onWheel);
            cancelSmoothScroll();
        };
    }, []);

    const resetNonce = usePhoneReset(s => s.nonce);
    useEffect(() => {
        if (!resetNonce) return;
        const scope = usePhoneReset.getState().scope;
        let cancelled = false;
        void (async () => {
            const res = await fetchNui<{ success?: boolean }>('sd-phone:settings:factoryReset', { scope })
                .catch(() => null);
            if (cancelled || (isFiveM && res?.success !== true)) return;
            setIsClosing(true);
            await new Promise(resolve => window.setTimeout(resolve, APP_CLOSE_MS));
            if (cancelled) return;
            applyLocalReset(scope);
        })();
        return () => { cancelled = true; };
    }, [resetNonce]);

    function applyLocalReset(scope: PhoneResetScope) {
        const doomed: string[] = [];
        for (let i = 0; i < window.localStorage.length; i++) {
            const k = window.localStorage.key(i);
            if (!k || !k.startsWith('sd-phone:')) continue;
            if (scope === 'settings' && RESET_KEEPS_LOCAL.some(p => k.startsWith(p))) continue;
            doomed.push(k);
        }
        for (const k of doomed) window.localStorage.removeItem(k);
        clearSessionState(scope === 'erase' ? '' : 'settings:');
        useThemeStore.getState().resetToDefaults(scope === 'erase');
        useThemeStore.getState().hydrate();
        void useNotifPrefsStore.getState().hydrate();
        if (scope === 'erase') {
            resetAuth();
            clearCustomInstalled();
            useMusicLibrary.getState().reset();
            useLocaleStore.getState().hydrate();
            resetContacts();
            setNotifs([]);
            setLockNotifs([]);
            setPeekNotif(null);
            useBadgeStore.getState().setServer({});
            setInstalledApps(new Set());
            setSavedLayout(null);
        }
        setCurrentApp(null);
        setLaunchOrigin(null);
        setLaunchExpand(false);
        setIsClosing(false);
        setRecentApps([]);
        setRetained([]);
        setForegroundKeys({});
        setSwitcherOpen(false);
        setSwitcherClosing(false);
        setSwitcherReady(false);
        setHomeEditing(false);
        setCcOpen(false);
        setFinishingSetup(false);
        setLocked(false);
        if (scope === 'erase') {
            setSetupHello(true);
            setSetup({ completed: !device.setup });
        }
    }

    const homeApps = useMemo(() => {
        if (!view) return null;
        const rawApps = [...view.apps, ...customDefs.filter(c => !view.apps.some(a => a.id === c.id))];
        const allApps = appLabels && Object.keys(appLabels).length
            ? rawApps.map(a => (appLabels[a.id] ? { ...a, label: appLabels[a.id] } : a))
            : rawApps;
        const effective = allApps.filter(a => !device.excludedApps.includes(a.id) && (a.base || installedApps.has(a.id) || downloadingIds.includes(a.id)));
        const ids = new Set(effective.map(a => a.id));
        const installable = ids.has('appstore')
            ? allApps.filter(a => !device.excludedApps.includes(a.id) && !ids.has(a.id))
            : undefined;
        return { effective, ids, installable };
    }, [view, customDefs, appLabels, installedApps, downloadingIds]);

    const deckActiveId = (!view || locked) ? null : currentApp;
    const deckLayer = (
        <div key="deck-root" className={theme === 'dark' ? 'dark' : undefined} data-dark-theme={darkTheme} data-light-theme={lightTheme} style={themeVars}>
            <AppDeck
                deckIds={deckIds}
                activeId={deckActiveId}
                splitId={splitId}
                switcherOpen={switcherOpen}
                switcherReady={switcherReady}
                closing={isClosing}
                foregroundKeys={foregroundKeys}
                launchOrigin={launchOrigin}
                launchExpand={launchExpand}
                ctx={deckCtx}
                onCloseDone={handleAnimEnd}
            />
        </div>
    );

    if (!view) {
        const lv = lastViewRef.current;
        const peekWall = resolveWallpaper(wallpaperLock || lv?.wallpaperLock || PEEK_FALLBACK_WALL);
        return (
            <>
                {deckLayer}
                <div key="shell-closed" className={theme === 'dark' ? 'dark' : undefined} data-dark-theme={darkTheme} data-light-theme={lightTheme} style={themeVars}>
                {peek && (
                    <PhoneShell peek={peek} frameColor={peekColor ?? frameColor} radioIsland={radioIsland} alarmIsland={{ ringing: !!ringingAlarm, since: ringingSince }}>
                        <div className="wallpaper absolute inset-0" style={{ backgroundImage: `url(${peekWall})` }} />
                        <div className="pointer-events-none absolute inset-0 bg-gradient-to-b from-black/30 via-black/5 to-transparent" />
                        <StatusBar
                            use24h={hour24}
                            signal={(airplaneMode || noSim || noService) ? 0 : peekBars}
                            showWifi={(airplaneMode || noSim || wifiConfigured) ? false : ((lv?.showWifi ?? true) && ccWifi)}
                            wifiBars={wifiBars}
                            battery={battery}
                            airplane={airplaneMode}
                            focus={focus}
                            noSim={noSim}
                            noService={noService || noServiceArea}
                            light
                        />
                        {callIncoming ? (
                            <CallPeekBanner name={callerName} number={callerNumber} />
                        ) : ringingAlarm ? (
                            <AlarmPeekBanner name={ringingAlarm.label} since={ringingSince} />
                        ) : (
                            <NotificationHost
                                items={peekNotif ? [peekNotif] : []}
                                placement="phone"
                                onDismiss={() => setPeekNotif(null)}
                                onOpen={() => setPeekNotif(null)}
                            />
                        )}
                    </PhoneShell>
                )}
                </div>
            </>
        );
    }

    const statusLight = locked || !currentApp || theme === 'dark';
    const homeWallpaper = wallpaperHome || view.wallpaperHome;
    const lockWallpaper = wallpaperLock || view.wallpaperLock;
    const { effective: effectiveApps, ids: effectiveIds, installable: installableApps } = homeApps!;

    const canShowSwitcher = recentApps.length > 0 || !!currentApp;

    const showSetup = device.setup
        && !setupCompleted
        && (!simEnabled || simProfileReady)
        && (!isFiveM || serverSetupDone !== null);

    const cameraMode = currentApp === 'camera' && !isClosing && !locked;
    const onCamera = cctvActive !== null || bodycamActive !== null;

    const onHomescreen = !showSetup && !locked && !currentApp;

    return (
        <>
        {deckLayer}
        <div key={showSetup ? 'setup' : locale} className={theme === 'dark' ? 'dark' : undefined} data-dark-theme={darkTheme} data-light-theme={lightTheme} style={themeVars}>
            {import.meta.env.DEV && (
                <div className="fixed start-3 top-3 z-[99999] flex max-w-[calc(100vw-24px)] flex-wrap items-start gap-1.5">
                    {device.setup && (
                        <button
                            type="button"
                            onClick={() => setSetup(prev => { const next = { ...prev, completed: !prev.completed }; saveSetup(next); return next; })}
                            className="rounded-md bg-black/70 px-2.5 py-1 text-[11px] font-semibold text-white ring-1 ring-white/20 hover:bg-black/90"
                        >
                            {showSetup ? 'Exit Setup' : 'Show Setup'}
                        </button>
                    )}
                    <BootReplayButton />
                    <button
                        type="button"
                        onClick={() => window.postMessage({ action: 'sd-phone:admin:open', data: { adminName: 'Dev Admin' } }, '*')}
                        className="rounded-md bg-black/70 px-2.5 py-1 text-[11px] font-semibold text-white ring-1 ring-white/20 hover:bg-black/90"
                    >
                        Admin
                    </button>
                    <button
                        type="button"
                        onClick={() => { ryDevToggleData(); window.location.reload(); }}
                        className="rounded-md bg-black/70 px-2.5 py-1 text-[11px] font-semibold text-white ring-1 ring-white/20 hover:bg-black/90"
                    >
                        {ryDevDataHidden() ? 'Ryde data: off' : 'Ryde data: on'}
                    </button>
                    <button
                        type="button"
                        onClick={() => window.postMessage({
                            action: 'sd-phone:payphone:open',
                            data: {
                                number:    '2085550142',
                                anonymous: false,
                                myNumber:  '2085559873',
                                favorites: [
                                    { name: 'Tommy V',      phone: '2085552398' },
                                    { name: 'Mechanic Joe', phone: '2085556641' },
                                    { name: 'Rosa',         phone: '2085551177' },
                                ],
                            },
                        }, '*')}
                        className="rounded-md bg-black/70 px-2.5 py-1 text-[11px] font-semibold text-white ring-1 ring-white/20 hover:bg-black/90"
                    >
                        Payphone
                    </button>
                    <button
                        type="button"
                        onClick={() => setHour24(!hour24)}
                        className="rounded-md bg-black/70 px-2.5 py-1 text-[11px] font-semibold text-white ring-1 ring-white/20 hover:bg-black/90"
                    >
                        {hour24 ? '24h: on' : '24h: off'}
                    </button>
                </div>
            )}
            <PhoneShell hidden={onCamera} cameraActive={cameraMode} landscape={cameraMode && landscape} entering={entering} leaving={leaving} onClose={closePhone} frameColor={frameColor} radioIsland={radioIsland} alarmIsland={{ ringing: !!ringingAlarm, since: ringingSince }}>
                {!(showSetup && setupHello && !noSim) && (
                    <StatusBar
                        use24h={hour24}
                        signal={(airplaneMode || noSim || noService) ? 0 : liveBars}
                        showWifi={(airplaneMode || noSim || wifiConfigured) ? false : (view.showWifi && ccWifi)}
                        wifiBars={wifiBars}
                        battery={battery}
                        airplane={airplaneMode}
                        focus={focus}
                        noSim={noSim}
                        noService={noService || noServiceArea}
                        light={noSim ? true : (showSetup ? false : (cameraMode ? true : (statusLightOverride ?? statusBarAutoLight ?? statusLight)))}
                        controlHint={!showSetup && !cameraMode && !ccOpen && !homeEditing && !noSim}
                        editing={homeEditing && onHomescreen}
                    />
                )}
                <VolumeHUD suppressed={ccOpen} />

                {noSim ? (
                    <NoSimScreen />
                ) : showSetup ? (
                    <Suspense fallback={null}>
                        <SetupFlow onDone={handleSetupDone} onHelloChange={setSetupHello} />
                    </Suspense>
                ) : locked ? (
                    <Lockscreen
                        use24h={hour24}
                        showDate={view.showDate}
                        wallpaper={lockWallpaper}
                        unlockTrigger={unlockTrigger}
                        onUnlock={() => setLocked(false)}
                        launchTrigger={launchTrigger}
                        onLaunch={launchPendingApp}
                        onOpenNotif={openLockNotif}
                        onDismissNotif={dismissLockNotif}
                        flashlightOn={flashlightOn}
                        onToggleFlashlight={toggleFlashlight}
                        onOpenCamera={openCameraFromLock}
                    />
                ) : (
                    !cameraMode && appsReady && (
                        <Homescreen
                            key={`${homeDensity}:${dockStyle}`}
                            apps={effectiveApps}
                            installableApps={installableApps}
                            dock={view.dock}
                            firstPageApps={view.firstPageApps}
                            wallpaper={homeWallpaper}
                            onLaunchApp={launchApp}
                            onUninstall={handleUninstallApp}
                            savedLayout={homeLayout}
                            onLayoutChange={handleSaveLayout}
                            onEditingChange={setHomeEditing}
                            homeActive={currentApp === null}
                            bloomOnMount={currentApp === null}
                        />
                    )
                )}

                {!showSetup && !locked && <AppResumeStage hasApp={currentApp !== null} />}

                {!showSetup && switcherOpen && !locked && (
                    <AppSwitcher
                        apps={effectiveApps}
                        recents={canShowSwitcher
                            ? (currentApp
                                ? [currentApp, ...recentApps.filter(id => id !== currentApp)].slice(0, RECENTS_CAP)
                                : recentApps
                              ).filter(id => effectiveIds.has(id))
                            : []}
                        closing={switcherClosing}
                        onDone={handleSwitcherDone}
                        onReady={handleSwitcherReady}
                        onOpen={(id, origin) => openAppById(id, origin)}
                        onRemove={handleRemoveFromRecents}
                        onRemoveAll={handleRemoveAll}
                        onDismiss={handleSwitcherDismiss}
                        onSplit={unfolded && !splitRightId ? handleSplitApp : undefined}
                        splitExclude={currentApp}
                    />
                )}

                {!showSetup && !locked && (
                    <SwipeHomeZone
                        hasOpenApp={!!currentApp}
                        onGoHome={handleCloseApp}
                        onShowSwitcher={canShowSwitcher ? handleShowSwitcher : undefined}
                    />
                )}

                {!onHomescreen && !showSetup && !hideHomeIndicator && (
                    <HomeIndicator
                        side={splitId ? (splitSide === 'left' ? 'right' : 'left') : 'full'}
                        onGoHome={
                            locked        ? () => setUnlockTrigger(n => n + 1)
                                : currentApp  ? handleCloseApp
                                : undefined
                        }
                        closing={isClosing}
                        passive={!locked && !showSetup}
                    />
                )}

                {splitId && !showSetup && !hideHomeIndicator && !locked && (
                    <HomeIndicator
                        side={splitSide}
                        onGoHome={() => useSplitStore.getState().close()}
                        passive={false}
                    />
                )}

                {device.calls && <CallLayer wallpaper={homeWallpaper} />}

                {ringingAlarm && (
                    <div className="absolute inset-0 z-30">
                        <AlarmRinging
                            name={ringingAlarm.label}
                            onStop={() => dismissAlarm(false)}
                            onKeep={() => dismissAlarm(true)}
                            canSnooze={!!ringingAlarm.snooze}
                            onSnooze={snoozeAlarm}
                            repeating={isRepeating(ringingAlarm)}
                        />
                    </div>
                )}

                {!locked && (
                    <BannerHost
                        placement="phone"
                        onDismiss={removeNotif}
                        onOpen={(it) => {
                            removeNotif(it.id);
                            const target = it.appId ?? it.app;
                            if (target && !showSetup) { applyNotifLink(it.link); openAppById(target, { x: 0.5, y: 0.1 }); }
                        }}
                    />
                )}

                {airshare[0] && (
                    <div className="absolute inset-x-0 top-0 z-[58] px-3">
                        <AirShareCard key={airshare[0].id} request={airshare[0]} onRespond={(a) => respondAirshare(airshare[0]!.id, a)} />
                    </div>
                )}

                {signReqs[0] && (
                    <Suspense fallback={null}>
                        <SignRequestLayer
                            key={signReqs[0].requestId}
                            request={signReqs[0]}
                            onDone={() => setSignReqs(prev => prev.slice(1))}
                        />
                    </Suspense>
                )}

                {shownIdCard && (
                    <ReceivedIdLayer key={shownIdCard.id} shown={shownIdCard} onDone={markIdSeen} />
                )}

                <ScannedMedicalLayer />

                {!showSetup && (
                    <>
                        {!ccOpen && !ncOpen && !ncClosing && !homeEditing && !locked && <NotificationCenterHotzone onOpen={() => setNcOpen(true)} />}
                        <NotificationCenter
                            open={ncOpen}
                            onClose={closeNc}
                            onOpen={openLockNotif}
                            onDismiss={dismissLockNotif}
                            onClearAll={() => { setLockNotifs([]); closeNc(); }}
                        />
                        {!ccOpen && !ncOpen && !ncClosing && !homeEditing && <ControlCenterHotzone onOpen={() => setCcOpen(true)} />}
                        <ControlCenter
                            open={ccOpen}
                            onClose={() => setCcOpen(false)}
                            onOpenApp={id => {
                                if (locked) { pendingCcApp.current = id; pendingLaunchLink.current = undefined; setLaunchTrigger(n => n + 1); }
                                else openAppById(id, { x: 0.5, y: 0.5 });
                            }}
                            onWifi={setCcWifi}
                        />
                    </>
                )}

                {finishingSetup && (
                    <div className="animate-finish-veil pointer-events-none absolute inset-0 z-[250] bg-base" />
                )}
            </PhoneShell>
        </div>
        <Suspense fallback={null}>
            {cctvActive && <CctvOverlay active={cctvActive} />}
            {bodycamActive && <BodycamOverlay active={bodycamActive} />}
        </Suspense>
        </>
    );
}




interface SwipeHomeZoneProps {
    hasOpenApp:     boolean;
    onGoHome:       () => void;
    onShowSwitcher: (() => void) | undefined;
}

function SwipeHomeZone({ hasOpenApp, onGoHome, onShowSwitcher }: SwipeHomeZoneProps) {
    const startY    = useRef(0);
    const fired     = useRef(false);
    const holdTimer = useRef<number | null>(null);

    const clearHold = useCallback(() => {
        if (holdTimer.current) {
            window.clearTimeout(holdTimer.current);
            holdTimer.current = null;
        }
    }, []);
    useEffect(() => clearHold, [clearHold]);

    const run = useCallback((action: HomeAction) => {
        if (action === 'switcher' && onShowSwitcher) onShowSwitcher();
        else if (action !== 'none') onGoHome();
    }, [onGoHome, onShowSwitcher]);

    return (
        <div
            className="peer absolute inset-x-0 bottom-0 z-50"
            style={{ height: 44, touchAction: 'none' }}
            onPointerDown={e => {
                startY.current = e.clientY;
                fired.current  = false;
                (e.currentTarget as HTMLElement).setPointerCapture(e.pointerId);
                clearHold();
                if (holdAction(hasOpenApp, !!onShowSwitcher) === 'switcher') {
                    holdTimer.current = window.setTimeout(() => {
                        holdTimer.current = null;
                        fired.current     = true;
                        run('switcher');
                    }, HOME_HOLD_MS);
                }
            }}
            onPointerMove={e => {
                const dy = startY.current - e.clientY;
                if (Math.abs(dy) > HOME_HOLD_SLOP) clearHold();
                if (fired.current) return;

                const action = swipeAction(dy, hasOpenApp, !!onShowSwitcher);
                if (action === 'none') return;
                fired.current = true;
                run(action);
            }}
            onPointerUp={() => {
                clearHold();
                if (fired.current) return;
                fired.current = true;
                run(tapAction(hasOpenApp));
            }}
            onPointerCancel={() => { clearHold(); fired.current = true; }}
        />
    );
}
