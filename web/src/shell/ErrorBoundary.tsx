import { Component } from 'react';
import type { ErrorInfo, ReactNode } from 'react';

import { t } from '@/i18n';
import { fetchNui, isFiveM } from '@/core/nui';

interface Props { children: ReactNode }
interface State { failed: boolean }

// How many times the whole interface may restart itself within RESTART_WINDOW_MS before it gives
// up and leaves the message up: an error the page hits on every mount must not loop forever.
const MAX_RESTARTS = 3;
const RESTART_WINDOW_MS = 60_000;
const RESTART_DELAY_MS = 600;

export class ErrorBoundary extends Component<Props, State> {
    state: State = { failed: false };
    private restarts: number[] = [];
    private timer: number | undefined;

    static getDerivedStateFromError(): State {
        return { failed: true };
    }

    componentDidCatch(error: Error, info: ErrorInfo) {
        console.error('[sd-phone] interface crashed:', error, info.componentStack);
        // The page owns the close key while the phone is up, so a crashed page used to leave the
        // player stuck with a cursor over nothing. The phone is closed from here, which gives the
        // game its input back...
        if (isFiveM) void fetchNui('sd-phone:close').catch(() => {});
        // ...and then the interface starts again, closed, so the next open works instead of
        // needing a resource restart. Only a few times a minute, in case it crashes on every mount.
        const now = Date.now();
        this.restarts = this.restarts.filter(at => now - at < RESTART_WINDOW_MS);
        if (this.restarts.length >= MAX_RESTARTS) return;
        this.restarts.push(now);
        window.clearTimeout(this.timer);
        this.timer = window.setTimeout(() => this.setState({ failed: false }), RESTART_DELAY_MS);
    }

    componentWillUnmount() {
        window.clearTimeout(this.timer);
    }

    render() {
        if (!this.state.failed) return this.props.children;
        return (
            <div
                style={{
                    position: 'fixed',
                    left: '50%',
                    bottom: 24,
                    transform: 'translateX(-50%)',
                    zIndex: 2147483647,
                    pointerEvents: 'none',
                    maxWidth: 420,
                    padding: '10px 14px',
                    borderRadius: 12,
                    background: 'rgba(20,20,22,0.92)',
                    color: '#fff',
                    font: '500 13px/1.45 -apple-system, "Segoe UI", system-ui, sans-serif',
                    textAlign: 'center',
                    boxShadow: '0 6px 24px rgba(0,0,0,0.45)',
                }}
            >
                {t('shell.crashMessage', 'The phone hit an error and had to stop. Ask an admin to restart sd-phone, and check the F8 console for the details to report.')}
            </div>
        );
    }
}

interface AppProps { children: ReactNode; resetKey: number; onClose: () => void }
interface AppState { failed: boolean; resetKey: number }

/**
 * One app's own boundary. An error inside an app used to take the entire phone down with it; now
 * that app alone shows an error with a way out, and the rest of the phone keeps working. Reopening
 * the app (a new resetKey) tries it again.
 */
export class AppErrorBoundary extends Component<AppProps, AppState> {
    state: AppState = { failed: false, resetKey: this.props.resetKey };

    static getDerivedStateFromError(): Partial<AppState> {
        return { failed: true };
    }

    // A reopen (new resetKey) clears the error during render rather than in componentDidUpdate.
    static getDerivedStateFromProps(props: AppProps, state: AppState): Partial<AppState> | null {
        return props.resetKey !== state.resetKey ? { failed: false, resetKey: props.resetKey } : null;
    }

    componentDidCatch(error: Error, info: ErrorInfo) {
        console.error('[sd-phone] app crashed:', error, info.componentStack);
    }

    render() {
        if (!this.state.failed) return this.props.children;
        return (
            <div className="absolute inset-0 flex flex-col items-center justify-center gap-4 bg-base px-10 text-center font-sf">
                <div className="text-[17px] font-semibold text-black dark:text-white">
                    {t('shell.appCrashTitle', 'This app stopped working')}
                </div>
                <div className="text-[14px] text-black/55 dark:text-white/55">
                    {t('shell.appCrashBody', 'Close it and open it again. If it keeps happening, check the F8 console for the details to report.')}
                </div>
                <button
                    type="button"
                    onClick={this.props.onClose}
                    className="rounded-full bg-ios-blue px-6 py-2.5 text-[15px] font-semibold text-white active:opacity-80"
                >
                    {t('shell.appCrashClose', 'Close')}
                </button>
            </div>
        );
    }
}
