/**
 * `zod` and `@hookform/resolvers` have to move together. Resolvers 3 recognises
 * a validation failure by `error.errors`, which zod 4 removed, so that pairing
 * throws out of the resolver instead of returning field errors: the form stops
 * submitting and shows nothing. Type-checking alone does not prove the pairing
 * works at runtime, so this does.
 */
import { describe, it, expect } from "vitest";
import { z } from "zod";
import { zodResolver } from "@hookform/resolvers/zod";

describe("zodResolver with the installed zod", () => {
  it("returns a nested validation failure as a field error instead of throwing", async () => {
    const schema = z.object({
      icp: z.object({ nicho: z.string().trim().min(1, "Nicho principal é obrigatório") }),
    });

    const result = await zodResolver(schema)({ icp: { nicho: "  " } }, undefined, {
      fields: {},
      shouldUseNativeValidation: false,
    });

    expect(result.errors).toMatchObject({
      icp: { nicho: { message: "Nicho principal é obrigatório" } },
    });
  });
});
