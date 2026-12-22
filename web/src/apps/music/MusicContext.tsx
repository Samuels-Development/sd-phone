import {
    createContext, useCallback, useContext, useEffect, useMemo, useRef, useState,
} from 'react';
import type { ReactNode } from 'react';

import { fetchNui } from '@/core/nui';
import type { ExternalNowPlayingTrack } from '@/core/types';
import { useNuiEvent } from '@/hooks/useNuiEvent';
import { isSourceAllowed, playableTracks, youtubeId, youtubePlaybackPossible } from './data';
import type { Track } from './data';

declare global {
    interface Window { YT?: any; onYouTubeIframeAPIReady?: () => void }
}

let ytApiPromise: Promise<void> | null = null;
function loadYouTubeApi(): Promise<void> {
    if (typeof window === 'undefined') return Promise.resolve();
    if (!youtubePlaybackPossible()) return Promise.resolve();
    if (window.YT && window.YT.Player) return Promise.resolve();
    if (!ytApiPromise) {
        ytApiPromise = new Promise<void>(resolve => {
            const prev = window.onYouTubeIframeAPIReady;
            window.onYouTubeIframeAPIReady = () => { prev?.(); resolve(); };
            const tag = document.createElement('script');
            tag.src = 'https://www.youtube.com/iframe_api';
            document.head.appendChild(tag);
        });
    }
    return ytApiPromise;
}

interface MusicCtx {
    current:  Track | null;
    playing:  boolean;
    volume:   number;
    shuffle:  boolean;
    repeat:   boolean;
    play:      (track: Track, queue?: Track[]) => void;
    stop:      () => void;
    toggle:    () => void;
    next:      () => void;
    prev:      () => void;
    seek:      (t: number) => void;
    setVolume: (v: number) => void;
    setShuffle: (v: boolean) => void;
    setRepeat:  (v: boolean) => void;
    requestOpen: () => void;
    openSignal:  number;
}

interface MusicProgress {
    time:     number;
    duration: number;
}

const Ctx = createContext<MusicCtx | null>(null);
export function useMusic(): MusicCtx {
    const c = useContext(Ctx);
    if (!c) throw new Error('useMusic must be used within MusicProvider');
    return c;
}

const OpenSignalCtx = createContext(0);
export function useMusicOpenSignal(): number {
    return useContext(OpenSignalCtx);
}

const ProgressCtx = createContext<MusicProgress | null>(null);
export function useMusicProgress(): MusicProgress {
    const c = useContext(ProgressCtx);
    if (!c) throw new Error('useMusicProgress must be used within MusicProvider');
    return c;
}

const isYt = (t: Track | null) => !!t && youtubeId(t.url) !== null;

const VOLUME_SAVE_MS = 400;

export function MusicProvider({ children }: { children: ReactNode }) {
    const audioRef  = useRef<HTMLAudioElement>(null);
    const ytHostRef = useRef<HTMLDivElement>(null);
    const ytRef     = useRef<any>(null);
    const ytReady   = useRef(false);
    const ytPlayerPromise = useRef<Promise<void> | null>(null);
    const handlers  = useRef<{ ended: () => void }>({ ended: () => {} });
    const wantPlay  = useRef(false);
    const timeRef   = useRef(0);

    const [current, setCurrent]   = useState<Track | null>(null);
    const [queue, setQueue]       = useState<Track[]>([]);
    const [playing, setPlaying]   = useState(false);
    const [time, setTime]         = useState(0);
    const [duration, setDuration] = useState(0);
    const [shuffle, setShuffle]   = useState(false);
    const [repeat, setRepeat]     = useState(false);
    const [openSignal, setOpenSignal] = useState(0);
    const [volume, setVolumeState] = useState(() => {
        const v = Number(window.localStorage.getItem('sd-phone:music:vol'));
        return isFinite(v) && v > 0 ? Math.min(1, v) : 1;
    });

    const [external, setExternal] = useState<{ appId: string; track: ExternalNowPlayingTrack } | null>(null);

    const extAppId   = external?.appId ?? null;
    const extTitle   = external?.track.title ?? '';
    const extArtist  = external?.track.artist ?? '';
    const extThumb   = external?.track.thumb;
    const extPlaying = external?.track.playing ?? false;

    useNuiEvent('sd-phone:nowPlaying:set', useCallback((data: { appId: string; track: ExternalNowPlayingTrack }) => {
        setExternal({ appId: data.appId, track: data.track });
    }, []));
    useNuiEvent('sd-phone:nowPlaying:clear', useCallback((data: { appId: string }) => {
        setExternal(cur => (cur?.appId === data.appId ? null : cur));
    }, []));

    useEffect(() => {
        if (extAppId) setPlaying(false);
    }, [extAppId]);

    const externalTrack = useMemo<Track | null>(() => {
        if (!extAppId) return null;
        return {
            id: `external:${extAppId}`,
            title:  extTitle,
            artist: extArtist,
            url:    '',
            thumb:  extThumb,
            addedAt: 0,
        };
    }, [extAppId, extTitle, extArtist, extThumb]);

    const volumeRef = useRef(volume);
    useEffect(() => { volumeRef.current = volume; }, [volume]);

    const ensureYtPlayer = useCallback((): Promise<void> => {
        if (ytPlayerPromise.current) return ytPlayerPromise.current;
        const attempt = (async () => {
            await loadYouTubeApi();
            if (ytRef.current || !ytHostRef.current || !window.YT?.Player) {
                ytPlayerPromise.current = null;
                return;
            }
            await new Promise<void>(resolve => {
                const done = () => { window.clearTimeout(guard); resolve(); };
                const guard = window.setTimeout(resolve, 3000);
                ytRef.current = new window.YT.Player(ytHostRef.current, {
                    height: '1', width: '1',
                    playerVars: { controls: 0, disablekb: 1, playsinline: 1 },
                    events: {
                        onReady: (e: any) => {
                            ytReady.current = true;
                            e.target?.setVolume?.(Math.round(volumeRef.current * 100));
                            done();
                        },
                        onStateChange: (e: any) => {
                            if (e.data === 0) handlers.current.ended();
                            else if (e.data === 1) setPlaying(true);
                            else if (e.data === 2 && !wantPlay.current) setPlaying(false);
                        },
                    },
                });
            });
        })();
        ytPlayerPromise.current = attempt;
        return attempt;
    }, []);

    useEffect(() => {
        if (!isYt(current)) return;
        const id = window.setInterval(() => {
            const p = ytRef.current;
            if (p && ytReady.current && p.getCurrentTime) {
                setTime(p.getCurrentTime() || 0);
                setDuration(p.getDuration() || 0);
            }
        }, 300);
        return () => window.clearInterval(id);
         
    }, [current]);

    useEffect(() => {
        const a = audioRef.current;
        if (!current) { a?.pause(); try { ytRef.current?.stopVideo?.(); } catch {} return; }
        if (!isSourceAllowed(current.url)) { a?.pause(); try { ytRef.current?.stopVideo?.(); } catch {} setPlaying(false); return; }
        const vid = youtubeId(current.url);
        if (vid) {
            a?.pause();
            const start = () => {
                ytRef.current?.loadVideoById?.(vid);
                if (!playing) window.setTimeout(() => ytRef.current?.pauseVideo?.(), 250);
            };
            if (ytReady.current) start();
            else void ensureYtPlayer().then(start);
        } else {
            try { ytRef.current?.stopVideo?.(); } catch {}
            if (a) {
                if (a.src !== current.url) { a.src = current.url; a.load(); }
                a.volume = volume;
                if (playing) a.play().catch(() => setPlaying(false));
            }
        }
        // eslint-disable-next-line react-hooks/exhaustive-deps
    }, [current]);

    useEffect(() => {
        if (!current) return;
        if (isYt(current)) {
            const p = ytRef.current;
            if (p && ytReady.current) { if (playing) p.playVideo?.(); else p.pauseVideo?.(); }
        } else {
            const a = audioRef.current;
            if (a) { if (playing) a.play().catch(() => setPlaying(false)); else a.pause(); }
        }
         
    }, [playing, current]);

    useEffect(() => {
        if (audioRef.current) audioRef.current.volume = volume;
        if (ytRef.current && ytReady.current) ytRef.current.setVolume?.(Math.round(volume * 100));
        const id = window.setTimeout(() => {
            try { window.localStorage.setItem('sd-phone:music:vol', String(volume)); } catch {}
        }, VOLUME_SAVE_MS);
        return () => window.clearTimeout(id);
    }, [volume]);

    useEffect(() => { timeRef.current = time; }, [time]);

    const play = useCallback((track: Track, q?: Track[]) => {
        if (!isSourceAllowed(track.url)) return;
        const list = playableTracks(q && q.length ? q : [track]);
        wantPlay.current = true;
        setQueue(list.length ? list : [track]);
        setCurrent(track);
        setPlaying(true);
    }, []);
    const toggle = useCallback(() => {
        if (current) setPlaying(p => { wantPlay.current = !p; return !p; });
    }, [current]);
    const stop = useCallback(() => {
        wantPlay.current = false;
        setPlaying(false);
        setCurrent(null);
        setQueue([]);
        setTime(0);
        setDuration(0);
    }, []);
    // A character logout: the song belonged to the character leaving, and the next one may have no
    // phone at all to stop it from.
    useNuiEvent('sd-phone:client:characterUnloaded', stop);

    const seek = useCallback((t: number) => {
        if (isYt(current)) ytRef.current?.seekTo?.(t, true);
        else if (audioRef.current) audioRef.current.currentTime = t;
        setTime(t);
    }, [current]);
    const step = useCallback((dir: 1 | -1) => {
        if (dir === -1 && timeRef.current > 3) { seek(0); return; }
        setCurrent(cur => {
            if (!cur) return cur;
            const list = playableTracks(queue.length ? queue : [cur]);
            const idx = list.findIndex(t => t.id === cur.id);
            if (idx < 0) return cur;
            let n: number;
            if (shuffle && list.length > 1) { do { n = Math.floor(Math.random() * list.length); } while (n === idx); }
            else n = (idx + dir + list.length) % list.length;
            wantPlay.current = true;
            setPlaying(true);
            return list[n];
        });
    }, [queue, shuffle, seek]);
    const next = useCallback(() => step(1), [step]);
    const prev = useCallback(() => step(-1), [step]);
    const setVolume = useCallback((v: number) => setVolumeState(Math.max(0, Math.min(1, v))), []);
    const requestOpen = useCallback(() => setOpenSignal(n => n + 1), []);

    handlers.current.ended = () => {
        if (repeat) { wantPlay.current = true; seek(0); setPlaying(true); }
        else next();
    };

    const externalAction = useCallback((action: 'toggle' | 'next' | 'prev' | 'seek', value?: number) => {
        if (!extAppId) return false;
        void fetchNui('sd-phone:nowPlaying:action', { appId: extAppId, action, value });
        return true;
    }, [extAppId]);
    const exposedToggle = useCallback(() => { if (!externalAction('toggle')) toggle(); }, [externalAction, toggle]);
    const exposedNext   = useCallback(() => { if (!externalAction('next'))   next(); },   [externalAction, next]);
    const exposedPrev   = useCallback(() => { if (!externalAction('prev'))   prev(); },   [externalAction, prev]);
    const exposedSeek   = useCallback((t: number) => { if (!externalAction('seek', t)) seek(t); }, [externalAction, seek]);

    const value = useMemo<MusicCtx>(() => ({
        current: extAppId ? externalTrack : current,
        playing: extAppId ? extPlaying : playing,
        volume, shuffle, repeat,
        play, stop,
        toggle: exposedToggle, next: exposedNext, prev: exposedPrev, seek: exposedSeek,
        setVolume, setShuffle, setRepeat,
        requestOpen, openSignal,
    }), [
        extAppId, extPlaying, externalTrack, current, playing, volume, shuffle, repeat,
        play, stop, exposedToggle, exposedNext, exposedPrev, exposedSeek,
        setVolume, setShuffle, setRepeat,
        requestOpen, openSignal,
    ]);

    const progress = useMemo<MusicProgress>(() => (
        external
            ? { time: external.track.position, duration: external.track.duration }
            : { time, duration }
    ), [external, time, duration]);

    return (
        <Ctx.Provider value={value}>
            <OpenSignalCtx.Provider value={openSignal}>
                <ProgressCtx.Provider value={progress}>
                    <audio
                        ref={audioRef}
                        onTimeUpdate={e => setTime(e.currentTarget.currentTime)}
                        onLoadedMetadata={e => setDuration(e.currentTarget.duration)}
                        onEnded={() => handlers.current.ended()}
                        onPlay={() => setPlaying(true)}
                        onPause={() => { if (!wantPlay.current) setPlaying(false); }}
                    />
                    <div style={{ position: 'fixed', width: 1, height: 1, left: -9999, top: -9999, opacity: 0, pointerEvents: 'none' }}>
                        <div ref={ytHostRef} />
                    </div>
                    {children}
                </ProgressCtx.Provider>
            </OpenSignalCtx.Provider>
        </Ctx.Provider>
    );
}
