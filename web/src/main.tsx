import React from 'react';
import ReactDOM from 'react-dom/client';

import '@fontsource/inter/latin-400.css';
import '@fontsource/inter/latin-500.css';
import '@fontsource/inter/latin-600.css';
import '@fontsource/inter/latin-700.css';
import '@fontsource/inter/latin-800.css';
import '@fontsource/inter/latin-900.css';

import '@fontsource/great-vibes/latin-400.css';
import '@fontsource/great-vibes/latin-ext-400.css';
import '@fontsource/great-vibes/cyrillic-400.css';
import '@fontsource/great-vibes/greek-ext-400.css';
import '@fontsource/great-vibes/vietnamese-400.css';

import { App } from './App';
import { ErrorBoundary } from '@/shell/ErrorBoundary';
import { useMocks } from '@/core/demo';
import { initTileCheck } from '@/apps/maps/tileCheck';
import { installScrollGuard } from '@/core/scrollGuard';
import { installPropScreenCapture } from '@/core/propScreenCapture';
import './index.css';

initTileCheck();
// Many fire-and-forget NUI calls (`void fetchNui(...)`) carry no catch of their own. A failed one is
// logged once, quietly, instead of surfacing as an uncaught error in the CEF console.
window.addEventListener('unhandledrejection', e => {
    console.warn('[sd-phone] unhandled rejection:', e.reason);
    e.preventDefault();
});
installScrollGuard();
installPropScreenCapture();

document.addEventListener('mousedown', e => {
    if ((e.target as HTMLElement | null)?.closest?.('.select-text')) return;
    const sel = window.getSelection();
    if (!sel || sel.isCollapsed) return;
    const anchor = sel.anchorNode;
    const host = anchor instanceof HTMLElement ? anchor : anchor?.parentElement;
    if (host?.isContentEditable) return;
    sel.removeAllRanges();
});

if (useMocks) {
    if (!localStorage.getItem('sd-phone:setup:v1')) localStorage.setItem('sd-phone:setup:v1', JSON.stringify({ completed: true, theme: 'light', wallpaper: 'lockscreen.jpg' }));
    if (!localStorage.getItem('sd-phone:cookie:v1')) localStorage.setItem('sd-phone:cookie:v1', JSON.stringify({ cookies: 25040, earned: 25040, owned: { cursor: 8, grandma: 4 }, achievements: ['a100', 'a1k', 'a10k', 'cps5'], rainOn: true }));
}

ReactDOM.createRoot(document.getElementById('root')!).render(
    <React.StrictMode>
        <ErrorBoundary>
            <App />
        </ErrorBoundary>
    </React.StrictMode>,
);
