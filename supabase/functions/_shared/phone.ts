// Brazilian WhatsApp number normalisation, edge-function copy.
//
// Three copies of this rule exist, each where it cannot be bypassed from the
// others' side:
//
//   - `private.normalize_whatsapp_number` (migration 20261209120000) -- the
//     database, which no writer gets past;
//   - `src/lib/phone.ts` -- the browser, which can tell the user what is wrong
//     before a connect is attempted;
//   - this file -- the edge functions, where n8n's own writes and lookups
//     arrive and where the Vite alias (`@/lib/...`) does not resolve.
//
// The block between the `rule:start` / `rule:end` markers below is compared
// character for character against the same block in `src/lib/phone.ts` by
// src/test/phone-normalization.test.ts, which fails if they drift. The SQL
// copy is checked against the same test's constants.

// --- rule:start ---
export function normalizeBrazilPhone(raw: string | null | undefined): string | null {
  if (raw === null || raw === undefined) return null;

  // A carrier/trunk prefix typed in front of the number ("011 9...") is not
  // part of it; stripping it before measuring keeps "011999999999" from being
  // read as a 12-digit international number.
  const digits = raw.replace(/\D/g, "").replace(/^0+/, "");
  if (digits === "") return null;

  // Local form, no country code.
  if (digits.length === 10 || digits.length === 11) return `55${digits}`;

  // Already carrying the country code.
  if ((digits.length === 12 || digits.length === 13) && digits.startsWith("55")) return digits;

  // Too short, too long, or a country code this product does not serve.
  return null;
}
// --- rule:end ---
