import { fetchNui, isFiveM } from '@/core/nui';
import { apiCall } from '@/core/api';

export interface DialResult {
    success:      boolean;
    message?:     string;
    messageKey?:  string;
    messageVars?: Record<string, string | number>;
    channel?:     number;
    voicemail?:   { number: string; name?: string };
}

export interface CallParty {
    name?:  string;
    number: string;
}

export interface CurrentCall {
    channel:  number;
    phase:    'incoming' | 'outgoing' | 'active';
    number:   string;
    name?:    string;
    elapsed:  number;
    video?:   boolean;
    others?:  CallParty[];
    pending?: CallParty | null;
}

let devChannel = 5000;
let devTimers: number[] = [];

function clearDevTimers(): void {
    for (const t of devTimers) window.clearTimeout(t);
    devTimers = [];
}

function devPost(action: string, data: unknown): void {
    window.postMessage({ action, data }, '*');
}

export async function dialCall(number: string, name?: string, video = false): Promise<DialResult> {
    if (!isFiveM) {
        const channel = ++devChannel;
        clearDevTimers();
        devPost('sd-phone:call:outgoing', { channel, number, name, video });
        devTimers.push(window.setTimeout(() => devPost('sd-phone:call:connected', { channel }), 2400));
        return { success: true, channel };
    }
    const res = await apiCall<{ channel?: number; voicemail?: { number: string; name?: string } }>(
        'sd-phone:call:dial', { number, video });
    return {
        success:     res.success,
        message:     res.message,
        messageKey:  res.messageKey,
        messageVars: res.messageVars,
        channel:     res.data?.channel,
        voicemail:   res.data?.voicemail,
    };
}

export async function acceptCall(channel: number): Promise<void> {
    if (!isFiveM) { devPost('sd-phone:call:connected', { channel }); return; }
    await fetchNui('sd-phone:call:accept', { channel });
}

export async function declineCall(channel: number): Promise<void> {
    if (!isFiveM) { clearDevTimers(); devPost('sd-phone:call:ended', { channel, reason: 'declined' }); return; }
    await fetchNui('sd-phone:call:decline', { channel });
}

export async function hangupCall(channel: number): Promise<void> {
    if (!isFiveM) { clearDevTimers(); devPost('sd-phone:call:ended', { channel, reason: 'hangup' }); return; }
    await fetchNui('sd-phone:call:hangup', { channel });
}

export async function addToCall(number: string): Promise<DialResult> {
    if (!isFiveM) {
        devPost('sd-phone:call:roster', { others: [{ number }], pending: null });
        return { success: true };
    }
    const res = await apiCall<{ channel: number }>('sd-phone:call:add', { number });
    return { success: res.success, message: res.message, channel: res.data?.channel };
}

/**
 * The server's view of this player's call, telling a failed request apart from "no call": acting
 * on a failure as if it were "no call" would hang up the screen of a call that is still live.
 */
export async function fetchCurrentCall(): Promise<{ ok: boolean; call: CurrentCall | null }> {
    if (!isFiveM) return { ok: false, call: null };
    try {
        const res = await apiCall<CurrentCall | null>('sd-phone:call:current');
        return { ok: res.success === true, call: res.success ? (res.data ?? null) : null };
    } catch {
        return { ok: false, call: null };
    }
}
