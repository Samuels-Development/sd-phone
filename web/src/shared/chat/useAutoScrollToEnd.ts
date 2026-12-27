import { useEffect, useLayoutEffect, useRef, type RefObject } from 'react';

import { isNearEnd } from '@/shell/hostScroll';

export function useAutoScrollToEnd<T extends HTMLElement>(ref: RefObject<T | null>, dep: unknown, enabled = true) {
    const pinned = useRef(true);

    useLayoutEffect(() => {
        if (!enabled) return;
        const el = ref.current;
        if (!el) return;
        el.scrollTop = el.scrollHeight;
        pinned.current = true;
    }, [ref, dep, enabled]);

    // Pictures get their height after the scroll above, which left the view partway up the thread.
    useEffect(() => {
        const el = ref.current;
        if (!el) return;
        el.setAttribute('data-stick-end', '');
        let last = el.scrollTop;
        const onScroll = () => {
            if (isNearEnd(el)) pinned.current = true;
            else if (el.scrollTop < last) pinned.current = false;
            last = el.scrollTop;
        };
        const onLoad = () => { if (pinned.current) el.scrollTop = el.scrollHeight; };
        el.addEventListener('scroll', onScroll, { passive: true });
        el.addEventListener('load', onLoad, true);
        return () => {
            el.removeEventListener('scroll', onScroll);
            el.removeEventListener('load', onLoad, true);
        };
    }, [ref]);
}
