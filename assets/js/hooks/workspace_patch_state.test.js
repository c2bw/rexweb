import test from "node:test";
import assert from "node:assert/strict";
import { syncDocumentTitle } from "./workspace_patch_state.js";

test("syncDocumentTitle updates document.title synchronously without requestAnimationFrame", () => {
  const doc = { title: "[1] working · RexWeb" };
  const el = { dataset: { pageTitle: "RexWeb" } };

  // Background tabs pause requestAnimationFrame; syncDocumentTitle must not depend on it.
  assert.equal(syncDocumentTitle(el, doc), true);
  assert.equal(doc.title, "RexWeb");

  // No-op when title already matches or attribute is missing/blank.
  assert.equal(syncDocumentTitle(el, doc), false);
  assert.equal(syncDocumentTitle({ dataset: { pageTitle: "   " } }, doc), false);
  assert.equal(syncDocumentTitle({ dataset: {} }, doc), false);
  assert.equal(doc.title, "RexWeb");
});
