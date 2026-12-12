/* 12 dec 2026 — een dagpas die ZONDER account gekocht is, hangt aan het anonieme RevenueCat-nummer van de installatie. Een dagpas
   staat niet in de winkelkwitantie: na "app verwijderen" was hij weg (operator: "Could not restore"). Op de iPhone bewaren we dat
   nummer daarom in de sleutelhanger, die het verwijderen van de app doorgaans overleeft, en enkel zolang de pas loopt. Android wist
   alles bij het verwijderen: daar is enkel een account betrouwbaar. */
import { Platform } from 'react-native';

const KEY = 'vz_guest_day_pass';

function store(): typeof import('expo-secure-store') | null {
  if (Platform.OS !== 'ios') return null;
  try {
    // eslint-disable-next-line @typescript-eslint/no-require-imports
    return require('expo-secure-store') as typeof import('expo-secure-store');
  } catch {
    return null; /* build zonder de module */
  }
}

export async function saveGuestPassId(anonRcId: string, untilMs: number): Promise<void> {
  const s = store();
  if (!s || !anonRcId.startsWith('$RCAnonymousID')) return;
  try {
    await s.setItemAsync(KEY, JSON.stringify({ id: anonRcId, until: untilMs }), {
      keychainAccessible: s.AFTER_FIRST_UNLOCK_THIS_DEVICE_ONLY,
    });
  } catch {
    /* mag een aankoop nooit breken */
  }
}

/** Het nummer van een nog lopende gast-dagpas op deze iPhone, of null. */
export async function readGuestPassId(): Promise<string | null> {
  const s = store();
  if (!s) return null;
  try {
    const raw = await s.getItemAsync(KEY);
    if (!raw) return null;
    const v = JSON.parse(raw) as { id?: string; until?: number };
    if (v.id?.startsWith('$RCAnonymousID') && typeof v.until === 'number' && v.until > Date.now()) return v.id;
    await s.deleteItemAsync(KEY);
    return null;
  } catch {
    return null;
  }
}

/** Zit de aankoop in een account, dan is het nummer niet meer nodig (en mag het na uitloggen niet terugkomen). */
export async function clearGuestPassId(): Promise<void> {
  const s = store();
  if (!s) return;
  try {
    await s.deleteItemAsync(KEY);
  } catch {
    /* stil */
  }
}
