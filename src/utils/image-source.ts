/* ─────────────────────────────────────────────────────────────────────────
   VIBEZCORE — bron voor een foto (20 okt 2026, operator: "alle foto's komen
   van het internet, kan je dat voor alles doen?").

   Zit de foto in de app (src/constants/bundled-images.ts, gegenereerd door
   scripts/bundle-remote-images.py), dan komt hij van het toestel: meteen
   zichtbaar, ook offline en bij de allereerste start. Anders — een nieuwe
   foto die nog niet gebundeld is — gewoon van de CDN, zoals voorheen.
   ───────────────────────────────────────────────────────────────────────── */

import type { ImageSourcePropType } from 'react-native';
import { BUNDLED_IMAGES } from '@/constants/bundled-images';

/* Door de operator aangeleverde foto's die (nog) niet op de CDN staan. Staan
   los van het gegenereerde bundled-images.ts, zodat een nieuwe run van het
   script ze niet terugzet. */
const LOCAL_OVERRIDES: Record<string, number> = {
  // 13 dec 2026: State Control-foto (parkour)
  'https://vibezcore-audio.b-cdn.net/images/Pic%20hero%20state%20control%20app%20.png': require('../../assets/images/cdn/state-control-parkour.webp'),
  // 13 dec 2026: intro, "Growth starts with one moment"
  'https://vibezcore-audio.b-cdn.net/images/pic%20your%20move%20.png': require('../../assets/images/cdn/growth-couple.webp'),
};

export function imageSource(uri: string | null | undefined): ImageSourcePropType {
  if (!uri) return { uri: '' };
  const local = LOCAL_OVERRIDES[uri] ?? BUNDLED_IMAGES[uri];
  return local !== undefined ? local : { uri };
}
