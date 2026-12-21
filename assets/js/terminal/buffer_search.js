/**
 * Zero-dependency in-pane scrollback search for ghostty-web terminals.
 *
 * Searches `term.buffer.active` lines case-insensitively, scrolls the matched
 * row into view, and highlights it via `term.select(col, row, length)`.
 */

function readAlignedLine(line, fallbackCols, wasmTerm = null, rowIndex = 0, scrollbackLen = 0) {
  if (!line) return { text: "", charToCol: [], charToEndCol: [] };
  if (typeof line.getCell !== "function") {
    const text = typeof line.translateToString === "function" ? line.translateToString(true) : "";
    const charToCol = [];
    const charToEndCol = [];
    for (let i = 0; i < text.length; i++) {
      charToCol.push(i);
      charToEndCol.push(i + 1);
    }
    return { text, charToCol, charToEndCol };
  }
  const len = line.length ?? fallbackCols;
  let out = "";
  const charToCol = [];
  const charToEndCol = [];
  for (let col = 0; col < len; col++) {
    const cell = line.getCell(col);
    if (!cell) {
      out += " ";
      charToCol.push(col);
      charToEndCol.push(col + 1);
      continue;
    }
    const width = typeof cell.getWidth === "function" ? cell.getWidth() : 1;
    if (width === 0) continue;

    const graphemeLen = cell.cell?.grapheme_len ?? 0;
    let chars = "";
    if (graphemeLen > 0 && wasmTerm) {
      chars =
        (rowIndex < scrollbackLen
          ? wasmTerm.getScrollbackGraphemeString?.(rowIndex, col)
          : wasmTerm.getGraphemeString?.(rowIndex - scrollbackLen, col)) || "";
    }
    if (!chars) chars = cell.getChars() || " ";

    const span = Math.max(1, width);
    out += chars;
    for (let i = 0; i < chars.length; i++) {
      charToCol.push(col);
      charToEndCol.push(col + span);
    }
  }
  const trimmed = out.trimEnd();
  return {
    text: trimmed,
    charToCol: charToCol.slice(0, trimmed.length),
    charToEndCol: charToEndCol.slice(0, trimmed.length),
  };
}

function originalSpansForLowercase(text) {
  const spans = [];
  let start = 0;
  for (const char of text) {
    const end = start + char.length;
    const span = { start, end };
    const lowerLength = char.toLowerCase().length;
    for (let i = 0; i < lowerLength; i++) spans.push(span);
    start = end;
  }
  return spans;
}

export class BufferSearch {
  constructor(term) {
    this.term = term;
    this.lastQuery = "";
    this.lastMatch = null;
    this.lastMatchText = "";
    this.cacheRevision = 0;
    this.cachedQuery = null;
    this.cachedBufKey = null;
    this.cachedMatches = null;
  }

  invalidate() {
    this.cacheRevision++;
    this.cachedQuery = null;
    this.cachedBufKey = null;
    this.cachedMatches = null;
  }

  getSelectedText() {
    return this.lastMatchText;
  }

  findNext(query) {
    return this.find(query, 1);
  }

  findPrevious(query) {
    return this.find(query, -1);
  }

  clearDecorations() {
    this.lastQuery = "";
    this.lastMatch = null;
    this.lastMatchText = "";
    this.invalidate();
    if (this.term && typeof this.term.clearSelection === "function") {
      this.term.clearSelection();
    }
  }

  find(rawQuery, direction) {
    if (!this.term || typeof rawQuery !== "string" || rawQuery.length === 0) {
      this.clearDecorations();
      return false;
    }

    const buf = this.term.buffer?.active;
    if (!buf || buf.length === 0) return false;

    const cols = this.term.cols || 80;
    const rows = this.term.rows || 24;
    const bufKey = `${this.cacheRevision}:${buf.type || "normal"}:${buf.length}:${cols}:${rows}`;
    let matches;

    if (this.cachedQuery === rawQuery && this.cachedBufKey === bufKey && this.cachedMatches) {
      matches = this.cachedMatches;
    } else {
      const needle = rawQuery.toLowerCase();
      matches = [];
      const scrollbackLen = buf.type === "alternate" ? 0 : Math.max(0, buf.length - rows);
      const wasmTerm = this.term.wasmTerm || null;

      for (let row = 0; row < buf.length; row++) {
        const line = buf.getLine(row);
        if (!line) continue;
        const { text, charToCol, charToEndCol } = readAlignedLine(line, cols, wasmTerm, row, scrollbackLen);
        const lower = text.toLowerCase();
        let idx = lower.indexOf(needle);
        if (idx === -1) continue;

        // Lowercase the whole line for context-sensitive casing, then map any expansions.
        const spans = lower.length === text.length ? null : originalSpansForLowercase(text);
        while (idx !== -1) {
          const lastIdx = idx + needle.length - 1;
          const start = spans?.[idx].start ?? idx;
          const end = spans?.[lastIdx].end ?? lastIdx + 1;
          const startCol = charToCol[start];
          const endCol = charToEndCol[end - 1];
          matches.push({
            row,
            col: startCol,
            length: Math.max(1, endCol - startCol),
            text: text.slice(start, end),
          });
          idx = lower.indexOf(needle, idx + 1);
        }
      }

      this.cachedQuery = rawQuery;
      this.cachedBufKey = bufKey;
      this.cachedMatches = matches;
    }

    if (matches.length === 0) {
      this.lastQuery = rawQuery;
      this.lastMatch = null;
      this.lastMatchText = "";
      this.term.clearSelection?.();
      return false;
    }

    let nextIndex = direction > 0 ? 0 : matches.length - 1;

    if (this.lastQuery === rawQuery && this.lastMatch) {
      const curIdx = matches.findIndex(
        (m) => m.row === this.lastMatch.row && m.col === this.lastMatch.col
      );
      if (curIdx !== -1) {
        nextIndex = (curIdx + direction + matches.length) % matches.length;
      }
    }

    const match = matches[nextIndex];
    this.lastQuery = rawQuery;
    this.lastMatch = match;
    this.lastMatchText = match.text;

    // Scroll so the matched row is visible in the viewport, then select using viewport-relative row
    const viewportScrollbackLen = Math.max(0, buf.length - rows);
    let currentViewportY =
      typeof this.term.getViewportY === "function" ? Math.round(this.term.getViewportY()) : 0;
    let visibleTop = Math.max(0, viewportScrollbackLen - currentViewportY);
    const visibleBottom = visibleTop + rows - 1;

    if (viewportScrollbackLen > 0 && typeof this.term.scrollLines === "function") {
      if (match.row < visibleTop) {
        this.term.scrollLines(match.row - visibleTop);
      } else if (match.row > visibleBottom) {
        this.term.scrollLines(match.row - visibleBottom);
      }
      currentViewportY =
        typeof this.term.getViewportY === "function" ? Math.round(this.term.getViewportY()) : 0;
      visibleTop = Math.max(0, viewportScrollbackLen - currentViewportY);
    }

    if (typeof this.term.select === "function") {
      const viewportRow = Math.max(0, Math.min(rows - 1, match.row - visibleTop));
      this.term.select(match.col, viewportRow, match.length);
    }

    return true;
  }
}
