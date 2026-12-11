// Brazilian WhatsApp number normalisation, browser copy.
//
// Why it exists at all: the number is what the per-tenant agent tables are
// named after (`crm_<number>`, `n8n_<number>`), and the Settings input was a
// free text field whose value went to the column untouched. Production ended
// up holding one number with no country code and a space in it, and another
// with a leading tab and a plus sign, neither of which can be
// part of an identifier, so those accounts could never be provisioned.
//
// The same rule lives in three places, each where the others cannot reach:
// `private.normalize_whatsapp_number` (migration 20261209120000) in the
// database, which no writer gets past; `supabase/functions/_shared/phone.ts`
// for the edge functions, where n8n's writes and lookups arrive and where this
// module's `@/` alias does not resolve; and here, the only one that can tell
// the user what is wrong before a connect is attempted.
//
// The block between the `rule:start` / `rule:end` markers is compared
// character for character against the edge copy by
// src/test/phone-normalization.test.ts, which also checks the SQL copy's
// constants. Change one, change all three.

/** 55 + DDD + 8 or 9 digits, or null when the input cannot be read as one. */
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

export function isValidBrazilPhone(raw: string | null | undefined): boolean {
  return normalizeBrazilPhone(raw) !== null;
}

/** "5511999998888" -> "+55 (11) 99999-8888". Display only; never stored. */
export function formatBrazilPhone(raw: string | null | undefined): string {
  const digits = normalizeBrazilPhone(raw);
  if (digits === null) return raw ?? "";
  const ddd = digits.slice(2, 4);
  const rest = digits.slice(4);
  const half = rest.length - 4;
  return `+55 (${ddd}) ${rest.slice(0, half)}-${rest.slice(half)}`;
}
