const NEAR_END = 28;

interface Mark {
    top:   number;
    left:  number;
    atEnd: boolean;
}

const marks = new WeakMap<HTMLElement, Map<Element, Mark>>();

export function isNearEnd(el: Element): boolean {
    return el.scrollHeight - el.scrollTop - el.clientHeight < NEAR_END;
}

/** Remembers where everything inside a deck host is scrolled to, for as long as the host is interactive. */
export function trackHostScroll(host: HTMLElement): void {
    const seen = new Map<Element, Mark>();
    marks.set(host, seen);
    host.addEventListener('scroll', e => {
        const el = e.target;
        if (!(el instanceof Element) || host.hasAttribute('inert')) return;
        seen.set(el, { top: el.scrollTop, left: el.scrollLeft, atEnd: isNearEnd(el) });
    }, { capture: true, passive: true });
}

/** The browser resets every scroller inside a node that is moved in the DOM, so put them back after a move.
 *  A scroller marked `data-stick-end` that was at its end goes to the end, past anything added meanwhile. */
export function restoreHostScroll(host: HTMLElement): void {
    const seen = marks.get(host);
    if (!seen) return;
    for (const [el, mark] of seen) {
        if (!host.contains(el)) { seen.delete(el); continue; }
        el.scrollTop  = mark.atEnd && el.hasAttribute('data-stick-end') ? el.scrollHeight : mark.top;
        el.scrollLeft = mark.left;
    }
}
