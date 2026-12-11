/**
 * Zero-dependency in-pane scrollback search for ghostty-web terminals.
 *
 * Searches `term.buffer.active` lines case-insensitively, scrolls the matched
 * row into view, and highlights it via `term.select(col, row, length)`.
 */

function readAlignedLine(line, fallbackCols) {
  if (!line) return "";
  if (typeof line.getCell !== "function") {
    return typeof line.translateToString === "function" ? line.translateToString(true) : "";
  }
  const len = line.length ?? fallbackCols;
  let out = "";
  for (let col = 0; col < len; col++) {
    const cell = line.getCell(col);
    if (!cell) {
      out += " ";
    } else {
      const chars = cell.getChars();
      if (chars) out += chars;
      else if (cell.getWidth() !== 0) out += " ";
    }
  }
  return out.trimEnd();
}

export class BufferSearch {
  constructor(term) {
    this.term = term;
    this.lastQuery = "";
    this.lastMatch = null;
    this.lastMatchText = "";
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

    const needle = rawQuery.toLowerCase();
    const matches = [];
    const cols = this.term.cols || 80;

    for (let row = 0; row < buf.length; row++) {
      const line = buf.getLine(row);
      if (!line) continue;
      const text = readAlignedLine(line, cols);
      const lower = text.toLowerCase();
      let idx = lower.indexOf(needle);
      while (idx !== -1) {
        matches.push({ row, col: idx, length: rawQuery.length, text: text.slice(idx, idx + rawQuery.length) });
        idx = lower.indexOf(needle, idx + 1);
      }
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
    const rows = this.term.rows || 24;
    const scrollbackLen = Math.max(0, buf.length - rows);
    let currentViewportY =
      typeof this.term.getViewportY === "function" ? Math.round(this.term.getViewportY()) : 0;
    let visibleTop = Math.max(0, scrollbackLen - currentViewportY);
    const visibleBottom = visibleTop + rows - 1;

    if (scrollbackLen > 0 && typeof this.term.scrollLines === "function") {
      if (match.row < visibleTop) {
        this.term.scrollLines(match.row - visibleTop);
      } else if (match.row > visibleBottom) {
        this.term.scrollLines(match.row - visibleBottom);
      }
      currentViewportY =
        typeof this.term.getViewportY === "function" ? Math.round(this.term.getViewportY()) : 0;
      visibleTop = Math.max(0, scrollbackLen - currentViewportY);
    }

    if (typeof this.term.select === "function") {
      const viewportRow = Math.max(0, Math.min(rows - 1, match.row - visibleTop));
      this.term.select(match.col, viewportRow, match.length);
    }

    return true;
  }
}
