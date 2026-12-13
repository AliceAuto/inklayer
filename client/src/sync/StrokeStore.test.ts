import * as Y from "yjs";
import { describe, expect, it } from "vitest";
import { StrokeStore } from "./StrokeStore";
import type { TextAnnotation } from "../model";

function text(id: string): TextAnnotation {
  return {
    id,
    page: 1,
    x: 10,
    y: 700,
    width: 120,
    fontSize: 14,
    color: 0x111827ff,
    text: "编辑文本",
    created: 1,
    author: "tester",
  };
}

describe("StrokeStore texts", () => {
  it("round-trips text and honours tombstones", () => {
    const doc = new Y.Doc();
    const store = new StrokeStore(doc);
    store.addText(text("a"));
    expect(store.listTexts(1)).toHaveLength(1);
    expect(store.getText("a")?.text).toBe("编辑文本");

    store.delete(["a"]);
    expect(store.listTexts(1)).toHaveLength(0);
    store.restore(["a"]);
    expect(store.listTexts(1)).toHaveLength(1);
    doc.destroy();
  });

  it("replaces an edited text value in place", () => {
    const doc = new Y.Doc();
    const store = new StrokeStore(doc);
    store.addText(text("a"));
    store.addText({ ...text("a"), text: "new" });
    expect(store.listTexts()).toHaveLength(1);
    expect(store.getText("a")?.text).toBe("new");
    doc.destroy();
  });
});
