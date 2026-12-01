import { useCallback, useEffect, useMemo, useState } from 'react';
import type { CSSProperties } from 'react';
import { Banknote, Check, CircleAlert, Landmark, X } from 'lucide-react';

import { t } from '@/i18n';
import { failText, type Envelope } from '@/core/api';
import { fetchNui } from '@/core/nui';
import { BUY_BG, ColourDot, money } from '@/casestore/ui';
import { REF_VIEWPORT_H, useViewportScale } from '@/device/viewport';
import { useNuiEvent } from '@/hooks/useNuiEvent';
import { frameHex } from '@/shell/frameColors';
import { HIDDEN_TEXT } from '@/shell/streamerMode';
import { useStreamerHidden } from '@/stores/themeStore';
import { Spinner } from '@/ui/Spinner';

/** The kinds of phone a store sells, in the order their tabs stand. */
export type PhoneKind = 'classic' | 'slate' | 'fold' | 'slatefold';

/** One phone on sale (server.phonestore CATALOG). */
export interface StorePhone {
    item:  string;
    label: string;
    color: string;
    kind:  PhoneKind;
    price: number;
}

/** What a phone is paid from. */
export type PayFrom = 'bank' | 'cash';

/** What the page opens with. */
export interface PhoneStoreState {
    store:    string | false;
    balance:  number;
    cash:     number;
    accounts: PayFrom[];
    phones:   StorePhone[];
}

interface Bought { balance: number; cash: number; account: PayFrom; item: string; label: string; price: number }

const KINDS: readonly PhoneKind[] = ['classic', 'slate', 'fold', 'slatefold'];
const PANEL_W = 1010;
const PANEL_H = 760;
const BOUGHT_MS = 6000;
const TAB_GAP = 6;
const SLIDE = 'cubic-bezier(0.32, 0.72, 0.24, 1)';

/** The panel is the case store's matte graphite; the shared controls read these. */
const PANEL_VARS = {
    '--label':       '255 255 255',
    '--hairline':    '255 255 255',
    '--ios-gray':    '142 147 157',
    '--base':        '10 11 13',
    '--surface':     '27 29 33',
    '--elevated':    '38 41 46',
    '--control':     '48 52 58',
    '--well':        '92 97 108',
    '--safe-top':    '0px',
    '--safe-bottom': '0px',
} as CSSProperties;

const PANEL: CSSProperties = {
    background: 'linear-gradient(180deg, #191b1f 0%, #131417 55%, #0f1012 100%)',
    boxShadow: '0 30px 80px rgba(0,0,0,0.65), 0 8px 24px rgba(0,0,0,0.5), inset 0 1px 0 rgba(255,255,255,0.07), inset 0 0 0 1px rgba(255,255,255,0.06)',
};

/** The picture an inventory shows for a phone item: sd-phone's own images folder. */
const picture = (item: string) => `../../images/${item}.png`;

function kindLabel(kind: PhoneKind): string {
    if (kind === 'slate') return t('phonestore.kindSlate', 'Slate');
    if (kind === 'fold') return t('phonestore.kindFold', 'Foldable');
    if (kind === 'slatefold') return t('phonestore.kindSlateFold', 'Foldable Slate');
    return t('phonestore.kindClassic', 'Classic');
}

/** A phone's name without the words its tab already says: "Foldable Rose Gold Phone" under Foldable is "Rose Gold". */
function shortLabel(label: string): string {
    const short = label.replace(/\bFoldable\b|\bSlate\b|\bPhone\b/g, '').replace(/\s+/g, ' ').trim();
    return short || label;
}

/** The phone store: every phone item on sale, by kind, with its inventory picture and price. */
export function PhoneStoreUI() {
    const [state, setState] = useState<PhoneStoreState | null>(null);
    const [kind, setKind] = useState<PhoneKind>('classic');
    const [picked, setPicked] = useState<string | null>(null);
    const [pay, setPay] = useState<PayFrom>('bank');
    const [turn, setTurn] = useState<'l' | 'r'>('r');
    const [busy, setBusy] = useState(false);
    const [error, setError] = useState<string | null>(null);
    const [bought, setBought] = useState<Bought | null>(null);
    const scale = useViewportScale();
    const hideBalance = useStreamerHidden('balance');

    const open = useCallback((raw: Partial<PhoneStoreState> | undefined) => {
        const phones = Array.isArray(raw?.phones) ? raw.phones.filter(p => p && typeof p.item === 'string') : [];
        const first = KINDS.find(k => phones.some(p => p.kind === k)) ?? 'classic';
        const accounts = (Array.isArray(raw?.accounts) ? raw.accounts : []).filter((a): a is PayFrom => a === 'bank' || a === 'cash');
        if (accounts.length === 0) accounts.push('bank');
        setState({ store: typeof raw?.store === 'string' ? raw.store : false, balance: Number(raw?.balance) || 0, cash: Number(raw?.cash) || 0, accounts, phones });
        setPay(accounts[0]);
        setKind(first);
        setPicked(phones.find(p => p.kind === first)?.item ?? null);
        setBusy(false);
        setError(null);
        setBought(null);
    }, []);
    const hide = useCallback(() => setState(null), []);

    useNuiEvent('sd-phone:phonestore:open', open);
    useNuiEvent('sd-phone:phonestore:close', hide);

    const leave = useCallback(() => {
        void fetchNui('sd-phone:phonestore:close', {});
        hide();
    }, [hide]);

    const visible = state !== null;
    useEffect(() => {
        if (!visible) return;
        const onKey = (e: KeyboardEvent) => {
            if (e.key !== 'Escape') return;
            e.stopImmediatePropagation();
            e.preventDefault();
            leave();
        };
        window.addEventListener('keydown', onKey, true);
        return () => window.removeEventListener('keydown', onKey, true);
    }, [visible, leave]);

    useEffect(() => {
        if (!bought) return;
        const id = window.setTimeout(() => setBought(null), BOUGHT_MS);
        return () => window.clearTimeout(id);
    }, [bought]);

    const kinds = useMemo(() => KINDS.filter(k => state?.phones.some(p => p.kind === k)), [state]);
    const shown = useMemo(() => state?.phones.filter(p => p.kind === kind) ?? [], [state, kind]);

    if (!state) return null;

    const phone = state.phones.find(p => p.item === picked) ?? null;
    const funds = pay === 'cash' ? state.cash : state.balance;
    const short = phone ? funds < phone.price : false;
    const tabAt = Math.max(0, kinds.indexOf(kind));

    function showKind(next: PhoneKind) {
        if (next === kind) return;
        setTurn(kinds.indexOf(next) > tabAt ? 'r' : 'l');
        setKind(next);
        setError(null);
        setPicked(state?.phones.find(p => p.kind === next)?.item ?? null);
    }

    async function buy() {
        if (!phone || busy || short) return;
        setBusy(true);
        setError(null);
        const res = await fetchNui<Envelope<Bought>>('sd-phone:phonestore:buy', { item: phone.item, account: pay });
        setBusy(false);
        if (!res?.success || !res.data) {
            setError(failText(res ?? {}, t('phonestore.buyFailed', 'That did not work. Try again.')));
            return;
        }
        setState(s => (s ? { ...s, balance: res.data!.balance, cash: res.data!.cash } : s));
        setBought(res.data);
    }

    let note: string;
    if (!phone) note = t('phonestore.pickOne', 'Pick a phone');
    else if (short) note = pay === 'cash' ? t('phonestore.shortCash', 'Not enough cash on you') : t('phonestore.short', 'Not enough money in the bank');
    else if (pay === 'cash') note = t('phonestore.leavesCash', 'Leaves {amount} in cash', { amount: hideBalance ? HIDDEN_TEXT : money(funds - phone.price) });
    else note = t('phonestore.leaves', 'Leaves {amount} in the bank', { amount: hideBalance ? HIDDEN_TEXT : money(funds - phone.price) });

    return (
        <div className="fixed inset-0 z-[400] select-none font-sf" style={{ background: 'rgba(4,5,7,0.55)' }} onPointerDown={leave}>
            <div className="absolute left-1/2 top-1/2" style={{ zoom: scale, width: PANEL_W, height: Math.min(PANEL_H, REF_VIEWPORT_H - 48), transform: 'translate(-50%, -50%)' }}>
                <div
                    data-ui-zoom
                    className="dark absolute inset-0 isolate flex flex-col overflow-hidden rounded-[18px] text-[#f2f3f5]"
                    style={{ ...PANEL_VARS, ...PANEL, animation: 'phonestore-in 0.34s cubic-bezier(0.22,0.9,0.3,1)' }}
                    onPointerDown={e => e.stopPropagation()}
                >
                    <div className="flex shrink-0 items-start gap-3 px-6 pt-[22px]">
                        <div className="min-w-0 flex-1">
                            <div className="text-[11px] font-semibold uppercase leading-none tracking-[0.14em] text-ios-gray">{t('phonestore.eyebrow', 'Phone Store')}</div>
                            <h1 className="mt-1.5 truncate text-[23px] font-semibold leading-[28px] tracking-[-0.015em] text-white">
                                {state.store || t('phonestore.fallback', 'Phones')}
                            </h1>
                            <div className="mt-1.5 flex items-center gap-4 text-[13.5px] text-ios-gray">
                                <span className="flex items-center gap-1.5">
                                    <Landmark className="h-[15px] w-[15px] shrink-0" strokeWidth={2.2} />
                                    <span>{t('phonestore.bank', 'Bank')}</span>
                                    <span className="font-semibold tabular-nums text-white">{hideBalance ? HIDDEN_TEXT : money(state.balance)}</span>
                                </span>
                                <span className="flex items-center gap-1.5">
                                    <Banknote className="h-[15px] w-[15px] shrink-0" strokeWidth={2.2} />
                                    <span>{t('phonestore.cash', 'Cash')}</span>
                                    <span className="font-semibold tabular-nums text-white">{hideBalance ? HIDDEN_TEXT : money(state.cash)}</span>
                                </span>
                            </div>
                        </div>
                        <button
                            type="button"
                            onClick={leave}
                            aria-label={t('phonestore.leave', 'Leave the store')}
                            title={t('phonestore.leave', 'Leave the store')}
                            className="mt-0.5 flex h-[34px] w-[34px] shrink-0 items-center justify-center rounded-[10px] bg-surface text-white/80 shadow-[inset_0_1px_0_rgba(255,255,255,0.07),0_1px_0_rgba(0,0,0,0.4)] transition-colors hover:text-white"
                        >
                            <X className="h-[19px] w-[19px]" strokeWidth={2.6} />
                        </button>
                    </div>

                    {kinds.length > 1 && (
                        <div role="tablist" className="relative mx-6 mt-4 flex shrink-0 rounded-[13px] bg-surface p-[4px]" style={{ gap: TAB_GAP, boxShadow: 'inset 0 0 0 1px rgba(255,255,255,0.05)' }}>
                            <span
                                aria-hidden
                                className="pointer-events-none absolute bottom-[4px] left-[4px] top-[4px] rounded-[10px]"
                                style={{
                                    width: `calc((100% - 8px - ${TAB_GAP * (kinds.length - 1)}px) / ${kinds.length})`,
                                    transform: `translateX(calc(${tabAt} * (100% + ${TAB_GAP}px)))`,
                                    transition: `transform 0.34s ${SLIDE}`,
                                    background: BUY_BG,
                                    boxShadow: '0 2px 10px rgba(240,154,18,0.28)',
                                }}
                            />
                            {kinds.map(k => {
                                const on = k === kind;
                                return (
                                    <button
                                        key={k}
                                        type="button"
                                        role="tab"
                                        aria-selected={on}
                                        onClick={() => showKind(k)}
                                        className={`relative h-[36px] flex-1 rounded-[10px] text-[14.5px] font-semibold transition-colors duration-200 ${on ? 'text-[#2b1703]' : 'text-ios-gray hover:text-white'}`}
                                    >
                                        {kindLabel(k)}
                                    </button>
                                );
                            })}
                        </div>
                    )}

                    <div key={kind} className="mt-3 min-h-0 flex-1 scroll-py-2 overflow-x-hidden overflow-y-auto px-6 pb-4 pt-1 [scrollbar-color:rgba(255,255,255,0.16)_transparent] [scrollbar-width:thin]">
                        <div className="grid grid-cols-7 gap-2.5" style={{ animation: `phonestore-grid-${turn} 0.3s ${SLIDE} both` }}>
                            {shown.map(p => {
                                const on = p.item === picked;
                                return (
                                    <button
                                        key={p.item}
                                        type="button"
                                        onClick={e => { setPicked(p.item); setError(null); e.currentTarget.scrollIntoView({ block: 'nearest', behavior: 'smooth' }); }}
                                        aria-pressed={on}
                                        title={p.label}
                                        className={`group relative flex flex-col items-center rounded-[13px] px-2 pb-2.5 pt-2 text-center transition-colors duration-150 ${on ? 'bg-elevated' : 'bg-surface hover:bg-elevated'}`}
                                        style={{ boxShadow: 'inset 0 0 0 1px rgba(255,255,255,0.05)' }}
                                    >
                                        <img
                                            src={picture(p.item)}
                                            alt=""
                                            draggable={false}
                                            loading="lazy"
                                            className="h-[84px] w-[84px] object-contain transition-transform duration-200 group-hover:scale-[1.06]"
                                        />
                                        <span className="mt-1 w-full truncate text-[12.5px] font-medium leading-tight text-white/90">{shortLabel(p.label)}</span>
                                        {on && <span aria-hidden className="pointer-events-none absolute inset-0 rounded-[13px]" style={{ boxShadow: 'inset 0 0 0 2px #F59E0B' }} />}
                                        <span className="mt-0.5 text-[12px] tabular-nums leading-tight text-ios-gray">{money(p.price)}</span>
                                    </button>
                                );
                            })}
                        </div>
                    </div>

                    <div className="shrink-0 border-t border-white/[0.06] px-6 pb-5 pt-4">
                        {bought ? (
                            <div className="flex items-center gap-3 rounded-[12px] bg-surface p-3.5 shadow-[inset_0_0_0_1px_rgba(245,165,36,0.45)]" style={{ animation: 'casestore-pop 0.32s cubic-bezier(0.22,0.9,0.3,1)' }}>
                                <span className="flex h-[30px] w-[30px] shrink-0 items-center justify-center rounded-full text-[#2b1703]" style={{ background: BUY_BG }}>
                                    <Check className="h-[17px] w-[17px]" strokeWidth={3.2} />
                                </span>
                                <div className="min-w-0 flex-1">
                                    <div className="truncate text-[15.5px] font-semibold leading-snug">{t('phonestore.bought', '{label} is in your pockets', { label: bought.label })}</div>
                                    <div className="text-[13.5px] leading-snug text-ios-gray">
                                        {bought.account === 'cash'
                                            ? t('phonestore.paidCash', '{amount} paid in cash. Use it to set it up.', { amount: money(bought.price) })
                                            : t('phonestore.paid', '{amount} paid from the bank. Use it to set it up.', { amount: money(bought.price) })}
                                    </div>
                                </div>
                                <button
                                    type="button"
                                    onClick={() => setBought(null)}
                                    className="h-[38px] shrink-0 rounded-[11px] bg-white/[0.08] px-4 text-[14.5px] font-semibold transition-transform duration-150 hover:bg-white/[0.12] active:scale-[0.98]"
                                >
                                    {t('phonestore.keepShopping', 'Keep Shopping')}
                                </button>
                            </div>
                        ) : (
                            <div className="flex items-center gap-4">
                                {phone && <img src={picture(phone.item)} alt="" draggable={false} className="h-[58px] w-[58px] shrink-0 object-contain" />}
                                <div className="min-w-0 flex-1">
                                    <div className="flex items-center gap-2">
                                        {phone && <ColourDot hex={frameHex(phone.color)} size={10} />}
                                        <span className="truncate text-[17px] font-semibold leading-tight">{phone ? phone.label : t('phonestore.pickOne', 'Pick a phone')}</span>
                                    </div>
                                    <div className={`mt-1 flex items-center gap-1.5 text-[13.5px] leading-tight ${error || short ? 'text-[#ff8a7a]' : 'text-ios-gray'}`}>
                                        {(error || short) && <CircleAlert className="h-[14px] w-[14px] shrink-0" strokeWidth={2.4} />}
                                        <span className="truncate">{error ?? note}</span>
                                    </div>
                                </div>
                                {state.accounts.length > 1 && (
                                    <div role="radiogroup" aria-label={t('phonestore.payWith', 'Pay with')} className="relative flex shrink-0 rounded-[13px] bg-surface p-[4px]" style={{ boxShadow: 'inset 0 0 0 1px rgba(255,255,255,0.05)' }}>
                                        <span
                                            aria-hidden
                                            className="pointer-events-none absolute bottom-[4px] left-[4px] top-[4px] rounded-[10px] bg-white/[0.13]"
                                            style={{ width: 'calc((100% - 8px) / 2)', transform: `translateX(${state.accounts.indexOf(pay) * 100}%)`, transition: `transform 0.28s ${SLIDE}` }}
                                        />
                                        {state.accounts.map(a => (
                                            <button
                                                key={a}
                                                type="button"
                                                role="radio"
                                                aria-checked={a === pay}
                                                onClick={() => { setPay(a); setError(null); }}
                                                className={`relative flex h-[40px] w-[92px] items-center justify-center gap-1.5 rounded-[10px] text-[14px] font-semibold transition-colors duration-200 ${a === pay ? 'text-white' : 'text-ios-gray hover:text-white'}`}
                                            >
                                                {a === 'cash' ? <Banknote className="h-[16px] w-[16px]" strokeWidth={2.2} /> : <Landmark className="h-[16px] w-[16px]" strokeWidth={2.2} />}
                                                {a === 'cash' ? t('phonestore.cash', 'Cash') : t('phonestore.bank', 'Bank')}
                                            </button>
                                        ))}
                                    </div>
                                )}
                                <button
                                    type="button"
                                    onClick={() => void buy()}
                                    disabled={!phone || busy || short}
                                    className="flex h-[48px] min-w-[190px] shrink-0 items-center justify-center rounded-[13px] px-6 text-[16px] font-semibold text-[#2b1703] transition-transform duration-150 active:scale-[0.98] disabled:opacity-45"
                                    style={{ background: BUY_BG }}
                                >
                                    {busy ? <Spinner /> : phone ? t('phonestore.buy', 'Buy · {amount}', { amount: money(phone.price) }) : t('phonestore.buyNone', 'Buy')}
                                </button>
                            </div>
                        )}
                    </div>
                </div>
            </div>
        </div>
    );
}
