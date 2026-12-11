/**
 * The WhatsApp number is not just a contact field: it is the name of the two
 * per-tenant tables the n8n agent workflows keep their state in (`crm_<number>`
 * and `n8n_<number>`). A number that cannot be part of an identifier means that
 * account can never be provisioned, and a missing `crm_` table means a lead
 * with no `agent_on_off` row, which the workflows read as *on* -- the agent
 * resumes messaging leads the operator switched off.
 *
 * Production held two such numbers, found on 2026-12-09: one with no country
 * code and a space in it, one with a leading tab and a plus sign. The cases
 * below reproduce those two shapes with invented numbers -- the real ones are
 * customer data and do not belong in the repository.
 *
 * The rule lives in two places on purpose -- `src/lib/phone.ts` for the client,
 * `private.normalize_whatsapp_number` for the database, which is the one no
 * writer can bypass (n8n writes to `profiles` too). Two copies of a rule drift,
 * so the last test here reads the migration and fails if they stop agreeing.
 */
import { describe, it, expect } from "vitest";
import { readFileSync } from "node:fs";
import {
  normalizeBrazilPhone,
  isValidBrazilPhone,
  formatBrazilPhone,
} from "@/lib/phone";

const MIGRATION =
  "supabase/migrations/20261209120000_provision_tenant_tables.sql";
const CLIENT_COPY = "src/lib/phone.ts";
const EDGE_COPY = "supabase/functions/_shared/phone.ts";

/** The text between the rule:start / rule:end markers, which is the rule itself. */
function ruleBlock(path: string): string {
  const src = readFileSync(path, "utf8");
  const start = src.indexOf("// --- rule:start ---");
  const end = src.indexOf("// --- rule:end ---");
  if (start === -1 || end === -1) {
    throw new Error(`${path} is missing the rule:start/rule:end markers`);
  }
  return src.slice(start + "// --- rule:start ---".length, end).trim();
}

describe("normalizeBrazilPhone", () => {
  it("fixes the two shapes production actually held", () => {
    // 11 digits, no country code -> 55 prefixed.
    expect(normalizeBrazilPhone("48 999998888")).toBe("5548999998888");
    // Leading tab and a plus sign, already carrying 55.
    expect(normalizeBrazilPhone("\t+5511999997777")).toBe("5511999997777");
  });

  it("accepts the shapes a user types", () => {
    expect(normalizeBrazilPhone("11 99999-8888")).toBe("5511999998888");
    expect(normalizeBrazilPhone("(11) 99999-8888")).toBe("5511999998888");
    expect(normalizeBrazilPhone("+55 11 99999-8888")).toBe("5511999998888");
    expect(normalizeBrazilPhone("5511999998888")).toBe("5511999998888");
    // Eight-digit local number: 10 digits local, 12 with the country code.
    expect(normalizeBrazilPhone("11 3333-4444")).toBe("551133334444");
  });

  it("drops a trunk prefix instead of reading it as a country code", () => {
    // "011999998888" is 12 digits, which would otherwise look international.
    expect(normalizeBrazilPhone("011999998888")).toBe("5511999998888");
  });

  it("refuses what it cannot read, rather than guessing", () => {
    expect(normalizeBrazilPhone("")).toBeNull();
    expect(normalizeBrazilPhone("   ")).toBeNull();
    expect(normalizeBrazilPhone(null)).toBeNull();
    expect(normalizeBrazilPhone(undefined)).toBeNull();
    expect(normalizeBrazilPhone("abc")).toBeNull();
    expect(normalizeBrazilPhone("99999")).toBeNull();          // too short
    expect(normalizeBrazilPhone("5511999998888123")).toBeNull(); // too long
    expect(normalizeBrazilPhone("351912345678")).toBeNull();   // 12 digits, not 55
    expect(normalizeBrazilPhone("12345678901234")).toBeNull();
  });

  it("is idempotent -- normalising a normalised number changes nothing", () => {
    const once = normalizeBrazilPhone("48 999998888");
    expect(normalizeBrazilPhone(once)).toBe(once);
  });

  it("always yields a name the per-tenant tables can use", () => {
    for (const raw of ["48 999998888", "\t+5511999997777", "11 99999-8888", "011999998888"]) {
      const n = normalizeBrazilPhone(raw);
      expect(n).not.toBeNull();
      // Same shape the provisioning function asserts before any DDL.
      expect(n!).toMatch(/^[0-9]{12,13}$/);
    }
  });
});

describe("isValidBrazilPhone", () => {
  it("agrees with normalizeBrazilPhone", () => {
    expect(isValidBrazilPhone("11 99999-8888")).toBe(true);
    expect(isValidBrazilPhone("48 999998888")).toBe(true);
    expect(isValidBrazilPhone("99999")).toBe(false);
    expect(isValidBrazilPhone("")).toBe(false);
  });
});

describe("formatBrazilPhone", () => {
  it("formats both lengths for display", () => {
    expect(formatBrazilPhone("5511999998888")).toBe("+55 (11) 99999-8888");
    expect(formatBrazilPhone("551133334444")).toBe("+55 (11) 3333-4444");
  });

  it("returns the input untouched when it cannot be read", () => {
    expect(formatBrazilPhone("abc")).toBe("abc");
    expect(formatBrazilPhone(null)).toBe("");
  });
});

describe("the three copies of the rule", () => {
  const sql = readFileSync(MIGRATION, "utf8");

  it("are identical between the browser and the edge functions", () => {
    // The edge copy exists because `@/lib/...` does not resolve under Deno, not
    // because the rule differs there. Character-for-character, or this test is
    // the only thing standing between the two and a silent divergence.
    expect(ruleBlock(EDGE_COPY)).toBe(ruleBlock(CLIENT_COPY));
  });

  it("state the same lengths and the same country code", () => {
    // Local form gets the country code added.
    expect(sql).toMatch(/length\(_digits\)\s+IN\s+\(10,\s*11\)/i);
    expect(sql).toContain("RETURN '55' || _digits");
    // Already-prefixed form is kept.
    expect(sql).toMatch(/length\(_digits\)\s+IN\s+\(12,\s*13\)/i);
    expect(sql).toMatch(/left\(_digits,\s*2\)\s*=\s*'55'/i);
    // Same trunk-prefix strip, same digits-only strip.
    expect(sql).toMatch(/regexp_replace\(_digits,\s*'\^0\+',\s*''\)/);
    expect(sql).toMatch(/regexp_replace\(_raw,\s*'\\D',\s*'',\s*'g'\)/);
  });

  it("keep provisioning behind the same digits-only assertion", () => {
    expect(sql).toMatch(/_number\s*!~\s*'\^\[0-9\]\{12,13\}\$'/);
  });

  it("provision from a trigger, not from a call the client could skip", () => {
    expect(sql).toMatch(/CREATE TRIGGER profiles_provision_tenant/i);
    expect(sql).toMatch(/CREATE TRIGGER profiles_normalize_whatsapp/i);
    // Both tables, or the agent has nowhere to keep conversation memory.
    expect(sql).toContain("'crm_' || _number");
    expect(sql).toContain("'n8n_' || _number");
  });
});
