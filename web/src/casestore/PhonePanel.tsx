import { useEffect, useRef, useState } from 'react';
import { Check, ChevronDown, Loader2 } from 'lucide-react';

import { t } from '@/i18n';
import { failText } from '@/core/api';
import { SegmentedControl } from '@/ui/SegmentedControl';
import { stylePhone, type PhoneLook, type PhoneOptions, type PhoneStyle, type TrimKind } from './casesApi';
import { labelOf, logoLabels, trimLabels } from './labels';
import { BUY_BG, PanelHead, Swatches } from './ui';

type Trims = Partial<Record<TrimKind, number>>;

interface Choices { logo?: string; trims: Trims }

/** A style of this phone, as the panel's choices. */
function choicesOf(phone: PhoneOptions, style: PhoneStyle | false): Choices {
    const trims: Trims = {};
    for (const kind of phone.trims) {
        const row = style ? style[kind] : undefined;
        if (typeof row === 'number') trims[kind] = row;
    }
    return { logo: style ? style.logo : undefined, trims };
}

/** The style a set of choices makes, or false for the server's own phone: no logo picked and
 *  nothing fitted. */
function styleOf({ logo, trims }: Choices): PhoneStyle | false {
    if (!logo && Object.keys(trims).length === 0) return false;
    return { ...(logo ? { logo } : {}), ...trims };
}

/** Whether two sets of choices give the same phone. No logo picked is the first logo offered. */
function same(a: Choices, b: Choices, first: string, kinds: TrimKind[]): boolean {
    if ((a.logo ?? first) !== (b.logo ?? first)) return false;
    return kinds.every(kind => a.trims[kind] === b.trims[kind]);
}

/** The store's Phone tab: the free choices about the phone itself, the logo on its back and the trims
 *  fitted to it. Its design (`look`) comes with the phone item and is not one of them; `name` is the
 *  item's label. A pick is tried on the phone on the counter, which this tab shows without a case,
 *  and nothing else changes until Save is pressed; the button and the line above it always say which
 *  of the two the player is looking at. `trim` is the trim row open, if any. */
export function PhonePanel({ phone, palette, look, name, trim, onTrim, onPhone }: {
    phone:    PhoneOptions;
    palette:  string[];
    look:     PhoneLook;
    name:     string;
    trim:     TrimKind | null;
    onTrim:   (kind: TrimKind | null) => void;
    onPhone:  (phone: PhoneOptions) => void;
}) {
    const [pending, setPending] = useState<Choices | null>(null);
    const [error, setError] = useState<string | null>(null);
    const [saving, setSaving] = useState(false);
    const [justSaved, setJustSaved] = useState(false);
    const seq = useRef(0);
    const rows = useRef<Partial<Record<TrimKind, HTMLDivElement | null>>>({});

    useEffect(() => {
        if (trim) rows.current[trim]?.scrollIntoView({ block: 'nearest', behavior: 'smooth' });
    }, [trim]);

    const shown = pending ?? choicesOf(phone, phone.style);
    const { trims } = shown;
    const logoChoices = phone.logos[look] ?? [];
    const logo = shown.logo ?? logoChoices[0] ?? '';
    const kept = choicesOf(phone, phone.saved);
    const dirty = !same(shown, kept, logoChoices[0] ?? '', phone.trims);

    /** Tries choices on the phone on the counter, or with `save` makes them the player's own. */
    async function apply(next: Choices, save = false) {
        const choices = { ...next, logo: next.logo && logoChoices.includes(next.logo) ? next.logo : undefined };
        const id = ++seq.current;
        setPending(choices);
        setError(null);
        setJustSaved(false);
        if (save) setSaving(true);
        const res = await stylePhone(styleOf(choices), save);
        if (res.success && res.data) onPhone(res.data);
        if (id !== seq.current) return;
        setPending(null);
        setSaving(false);
        if (res.success && res.data) setJustSaved(save);
        else setError(failText(res, t('cases.phoneStyleFailed', 'Your phone could not be changed. Try again.')));
    }

    const logoNames = logoLabels();
    const trimNames = trimLabels();

    return (
        <div className="flex min-h-0 flex-1 flex-col">
            <div className="relative min-h-0 flex-1 overflow-y-auto no-scrollbar rounded-[14px] bg-base px-3 pb-4 shadow-[inset_0_0_0_1px_rgba(255,255,255,0.05)]">
                <p className="px-1 pt-3 text-[13px] leading-snug text-ios-gray">
                    {name
                        ? t('cases.phoneIsItsDesign', '{phone}. The design is the phone itself; logo and trims are yours to choose.', { phone: name })
                        : t('cases.phoneDesignNote', 'The design is the phone itself; logo and trims are yours to choose.')}
                </p>
                <p className="mt-2 rounded-[12px] bg-surface px-3 py-2.5 text-[12.5px] leading-snug text-white/75 ring-1 ring-white/[0.06]">
                    {t('cases.phoneNotAnItem', 'This is a setting on your phone, not an item like a case. It is free: pick what you like, press Save, and the phones you carry have it straight away.')}
                </p>

                {logoChoices.length > 1 && (
                    <section>
                        <PanelHead title={t('cases.phoneLogo', 'Logo')} value={labelOf(logoNames, logo)} />
                        <SegmentedControl
                            value={logo}
                            onChange={id => { if (id !== logo) void apply({ ...shown, logo: id }); }}
                            options={logoChoices.map(id => ({ value: id, label: labelOf(logoNames, id) }))}
                            slide
                        />
                    </section>
                )}

                {phone.trims.length > 0 && (
                    <section className={logoChoices.length > 1 ? 'mt-3' : ''}>
                        <PanelHead title={t('cases.phoneTrims', 'Trims')} />
                        <div className="flex flex-col gap-2">
                            {phone.trims.map(kind => {
                                const row = trims[kind];
                                const fitted = typeof row === 'number';
                                const open = trim === kind;
                                return (
                                    <div
                                        key={kind}
                                        ref={el => { rows.current[kind] = el; }}
                                        className="scroll-mt-[44px] scroll-mb-3 overflow-hidden rounded-[16px] bg-surface ring-1 ring-white/[0.06]"
                                    >
                                        <button
                                            type="button"
                                            aria-expanded={open}
                                            onClick={() => onTrim(open ? null : kind)}
                                            className="flex h-[58px] w-full items-center gap-3 px-3.5 text-start transition-colors duration-150 hover:bg-white/[0.03]"
                                        >
                                            <span
                                                className="h-[26px] w-[26px] shrink-0 rounded-full transition-colors duration-200"
                                                style={{
                                                    background: fitted ? palette[row] : 'transparent',
                                                    boxShadow: fitted ? 'inset 0 0 0 1px rgba(0,0,0,0.14)' : 'inset 0 0 0 1.5px rgb(var(--label) / 0.18)',
                                                }}
                                            />
                                            <span className="min-w-0 flex-1">
                                                <span className="block truncate text-[15.5px] font-semibold leading-tight">{trimNames[kind]?.name ?? kind}</span>
                                                <span className="mt-0.5 block truncate text-[12.5px] leading-tight text-ios-gray">{trimNames[kind]?.blurb}</span>
                                            </span>
                                            <ChevronDown className={`h-[17px] w-[17px] shrink-0 text-white/45 transition-transform duration-200 ${open ? 'rotate-180' : ''}`} strokeWidth={2.4} />
                                        </button>
                                        {open && (
                                            <div className="px-1.5 pb-1">
                                                <div className="px-1 pb-1.5">
                                                    <button
                                                        type="button"
                                                        aria-pressed={!fitted}
                                                        onClick={() => {
                                                            if (!fitted) return;
                                                            const next = { ...trims };
                                                            delete next[kind];
                                                            void apply({ ...shown, trims: next });
                                                        }}
                                                        className={`flex h-[36px] w-full items-center justify-center gap-1.5 rounded-[10px] text-[14px] font-semibold transition-[transform,background-color,color] duration-150 active:scale-[0.98] ${
                                                            fitted
                                                                ? 'bg-white/[0.06] text-white/75 hover:bg-white/[0.1] hover:text-white'
                                                                : 'bg-control text-white shadow-[0_0_0_2px_#F59E0B]'
                                                        }`}
                                                    >
                                                        {!fitted && <Check className="h-[15px] w-[15px] text-[#F5A524]" strokeWidth={3} />}
                                                        {t('cases.trimStandard', 'Standard')}
                                                    </button>
                                                </div>
                                                <Swatches
                                                    palette={palette}
                                                    value={fitted ? row : -1}
                                                    onChange={r => { if (r !== row) void apply({ ...shown, trims: { ...trims, [kind]: r } }); }}
                                                />
                                            </div>
                                        )}
                                    </div>
                                );
                            })}
                        </div>
                        <p className="mt-2.5 px-1 text-[12.5px] leading-snug text-ios-gray">
                            {t('cases.phoneTrimsNote', 'Trims stay on the phone under any case. Other players see them.')}
                        </p>
                    </section>
                )}
            </div>

            <p
                role="status"
                className={`flex shrink-0 items-center justify-center gap-1.5 px-1 pt-3 text-center text-[13px] leading-[18px] ${
                    error ? 'font-medium text-ios-red' : dirty ? 'font-medium text-[#F5A524]' : 'text-ios-gray'
                }`}
            >
                <span className="truncate">
                    {error
                        ?? (dirty
                            ? t('cases.phoneNotSaved', 'Only a preview so far. Save to put it on your phone.')
                            : justSaved
                                ? t('cases.phoneSaved', 'Saved. Your phone has it now.')
                                : t('cases.phoneAsSaved', 'This is how your phone is now.'))}
                </span>
            </p>
            <div className="flex shrink-0 gap-2 pt-2">
                {dirty && !saving && (
                    <button
                        type="button"
                        onClick={() => void apply(kept)}
                        className="h-[46px] shrink-0 rounded-[14px] bg-white/[0.07] px-4 text-[15px] font-semibold text-white/80 transition-[transform,background-color] duration-150 hover:bg-white/[0.11] active:scale-[0.98]"
                    >
                        {t('cases.phoneUndo', 'Undo')}
                    </button>
                )}
                <button
                    type="button"
                    disabled={!dirty || saving}
                    onClick={() => void apply(shown, true)}
                    className={`flex h-[46px] min-w-0 flex-1 items-center justify-center gap-2 rounded-[14px] text-[15.5px] font-semibold transition-[transform,opacity] duration-150 ${
                        dirty ? 'text-black active:scale-[0.98]' : 'bg-white/[0.06] text-white/45'
                    }`}
                    style={dirty ? { background: BUY_BG } : undefined}
                >
                    {saving
                        ? <Loader2 className="h-[17px] w-[17px] shrink-0 animate-spin" strokeWidth={2.6} />
                        : !dirty && <Check className="h-[17px] w-[17px] shrink-0" strokeWidth={3} />}
                    <span className="truncate">
                        {saving
                            ? t('cases.phoneSaving', 'Saving...')
                            : dirty
                                ? t('cases.phoneSave', 'Save to my phone')
                                : t('cases.phoneSavedButton', 'Saved')}
                    </span>
                </button>
            </div>
        </div>
    );
}
