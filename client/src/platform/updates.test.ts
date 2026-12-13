import { describe, expect, it } from "vitest";
import { compareVersions, isNewerVersion } from "./updates";

describe("release version comparison", () => {
  it("compares numeric components", () => {
    expect(compareVersions("0.2.0", "0.1.9")).toBeGreaterThan(0);
    expect(compareVersions("1.0.0", "1.0.0")).toBe(0);
    expect(compareVersions("0.1.0", "0.1.1")).toBeLessThan(0);
  });

  it("ignores prerelease suffixes and leading v", () => {
    expect(isNewerVersion("v0.2.0-beta.1", "0.1.9")).toBe(true);
    expect(isNewerVersion("0.1.0", "0.1.0")).toBe(false);
  });
});
