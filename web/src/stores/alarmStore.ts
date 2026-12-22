import { create } from 'zustand';

import { deleteAlarm as apiDelete, getAlarms, saveAlarm as apiSave } from '@/apps/clock/clockApi';
import type { AlarmDef } from '@/apps/clock/data';


interface AlarmState {
    alarms:     AlarmDef[];
    loaded:     boolean;
    testNonce:  number;
    resetNonce: number;
}

const useAlarmStore = create<AlarmState>(() => ({ alarms: [], loaded: false, testNonce: 0, resetNonce: 0 }));

let started  = false;
let fetching = false;
// Bumped by every load and by resetAlarms, so a list requested for the previous character or SIM
// can never land on the next one.
let generation = 0;

const byTime = (list: AlarmDef[]) =>
    [...list].sort((a, b) => (a.hour * 60 + a.minute) - (b.hour * 60 + b.minute));

function commit(next: AlarmDef[]) {
    useAlarmStore.setState({ alarms: byTime(next) });
}

export function hydrateAlarms(force = false): void {
    if (!force && (fetching || started)) return;
    started  = true;
    fetching = true;
    const mine = ++generation;
    void getAlarms()
        .then(list => { if (mine === generation) useAlarmStore.setState({ alarms: byTime(list), loaded: true }); })
        .catch(() => {})
        .finally(() => { if (mine === generation) fetching = false; });
}

/**
 * Drops the alarms held for the previous character or SIM and loads the current one's. Without it
 * the old list kept firing for the new character until the phone was opened, and dismissing one
 * saved it under the new owner. Also announced to the shell (onAlarmsReset) so an alarm ringing or
 * snoozed for the previous owner stops with it.
 */
export function resetAlarms(): void {
    generation++;
    started  = false;
    fetching = false;
    useAlarmStore.setState(s => ({ alarms: [], loaded: false, resetNonce: s.resetNonce + 1 }));
    hydrateAlarms(true);
}

export function onAlarmsReset(handler: () => void): () => void {
    return useAlarmStore.subscribe((s, prev) => { if (s.resetNonce !== prev.resetNonce) handler(); });
}

export function saveAlarm(a: AlarmDef): void {
    const cur = useAlarmStore.getState().alarms;
    commit(cur.some(x => x.id === a.id) ? cur.map(x => (x.id === a.id ? a : x)) : [...cur, a]);
    void apiSave(a);
}

export function removeAlarm(id: string): void {
    commit(useAlarmStore.getState().alarms.filter(x => x.id !== id));
    void apiDelete(id);
}

export function toggleAlarm(id: string): void {
    const cur = useAlarmStore.getState().alarms.find(a => a.id === id);
    if (cur) saveAlarm({ ...cur, enabled: !cur.enabled });
}

export function disableAlarm(id: string): void {
    const cur = useAlarmStore.getState().alarms.find(a => a.id === id);
    if (cur && cur.enabled) saveAlarm({ ...cur, enabled: false });
}

export function alarmsSnapshot(): AlarmDef[] { return useAlarmStore.getState().alarms; }

export function useAlarms(): { alarms: AlarmDef[]; loaded: boolean } {
    const alarms = useAlarmStore(s => s.alarms);
    const loaded = useAlarmStore(s => s.loaded);
    return { alarms, loaded };
}

export function requestTestAlarm(): void {
    useAlarmStore.setState(s => ({ testNonce: s.testNonce + 1 }));
}

export function onTestAlarm(handler: () => void): () => void {
    return useAlarmStore.subscribe((s, prev) => { if (s.testNonce !== prev.testNonce) handler(); });
}
