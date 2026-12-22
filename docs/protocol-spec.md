# Org-WriteNotes Wire Protocol Specification (v2.0)

Org-WriteNotes communicates between **GNU Emacs** (`org-writenotes.el`) and the **Android / iPadOS / Linux Companion Apps** over a single RFC 6455 **WebSocket** connection using **JSON-RPC 2.0** text frames.

---

## 1. Transport & Pairing Modes

### 1.1 Mode A: Loopback / ADB USB Tunnel (Zero-Config)
- Emacs binds `127.0.0.1:9876` and runs `adb reverse tcp:9876 tcp:9876` via `M-x org-writenotes-connect-adb`.
- Companion clients on the local machine or USB-tethered Android device connect to `ws://127.0.0.1:9876`.
- Loopback connections (`127.0.0.1`, `localhost`, `::1`) do not require a session token unless `org-writenotes-require-session-token` is non-nil. Browser `Origin` headers not listed in `org-writenotes-allowed-origins` are rejected during the HTTP upgrade.

### 1.2 Mode B: LAN / Tailscale / iPadOS USB Network (256-Bit Token Pairing)
- Any non-loopback `org-writenotes-host` binding (`0.0.0.0` via `M-x org-writenotes-pair-qr` or `M-x org-writenotes-connect-ipad`, or a Tailscale `100.x.y.z` interface via `M-x org-writenotes-pair-tailscale`) **always** enforces a 256-bit CSPRNG hex session token (`org-writenotes--session-token`).
- Pairing displays a JSON QR payload and, for iPadOS, an `orgwritenotes://connect` deep link:
  ```json
  {
    "v": 1,
    "url": "ws://192.168.1.42:9876",
    "token": "8f9d2a..."
  }
  ```
- Clients must send `session.hello` as the first request; after `org-writenotes-max-auth-failures` failed token attempts the socket is closed (`auth.ratelimit`).

---

## 2. Core Data Structures

### 2.1 `NodeId` Format
Node identifiers reference an absolute Org file path (`.org`, `.org.gpg`, `.org.age`, or `.org_archive`) combined with either a stable `:ID:` property or a 1-based line number:
- `file:/home/user/org/tasks.org::id:4f8c9a12-3b2a-4d1e-9c0f-1a2b3c4d5e6f`
- `file:/home/user/org/tasks.org::line:142`

### 2.2 `OrgNodeSummary` (Sidebar / Agenda / Search)
```json
{
  "nodeId": "file:/home/user/org/tasks.org::id:4f8c9a12-3b2a-4d1e-9c0f-1a2b3c4d5e6f",
  "filePath": "/home/user/org/tasks.org",
  "level": 2,
  "todoKeyword": "TODO",
  "priority": "A",
  "title": "Design System Architecture for Sync Engine",
  "tags": ["design", "arch"],
  "scheduled": "<2026-11-03 Tue>",
  "deadline": null,
  "sketchCount": 1,
  "agendaLabel": "14:30"
}
```

### 2.3 `OrgNodeSnapshot` (Block-Interleaved Hybrid Model)
An Org subtree's direct body is decomposed into ordered blocks (`paragraph`, `checklist`, `ink_canvas`, `code_block`, `table`) with 1-based `startLine` and `endLine` positions for conflict-tolerant line-based mutations:

```json
{
  "nodeId": "file:/home/user/org/tasks.org::id:4f8c9a12-3b2a-4d1e-9c0f-1a2b3c4d5e6f",
  "etag": "sha1-4b825dc642cb6eb9",
  "filePath": "/home/user/org/tasks.org",
  "header": {
    "level": 2,
    "todoKeyword": "TODO",
    "todoKeywordsAll": ["TODO", "NEXT", "WAIT", "DONE"],
    "priority": "A",
    "title": "Design System Architecture for Sync Engine",
    "tags": ["design", "arch"],
    "scheduled": "<2026-11-03 Tue>",
    "deadline": null,
    "checkboxProgress": "2/3",
    "breadcrumbs": ["Projects", "Design System Architecture for Sync Engine"],
    "parentNodeId": "file:/home/user/org/tasks.org::id:parent-001",
    "clockedIn": false,
    "clockedMinutes": 25,
    "properties": {
      "ID": "4f8c9a12-3b2a-4d1e-9c0f-1a2b3c4d5e6f"
    }
  },
  "blocks": [
    {
      "blockId": "blk-1",
      "type": "checklist",
      "startLine": 147,
      "endLine": 149,
      "items": [
        { "index": 0, "line": 147, "state": "checked", "text": "Define JSON-RPC framing" },
        { "index": 1, "line": 148, "state": "partial", "text": "Test ADB reverse socket" },
        { "index": 2, "line": 149, "state": "unchecked", "text": "Implement delta stroke streaming" }
      ]
    },
    {
      "blockId": "blk-2",
      "type": "ink_canvas",
      "startLine": 151,
      "endLine": 151,
      "fileName": "design-system-arch-20261102-153000.svgz",
      "linkText": "[[file:./writenotes/design-system-arch-20261102-153000.svgz]]",
      "width": 1200,
      "height": 800,
      "xRuling": 40,
      "yRuling": 40,
      "etag": "e5b8c2a1...",
      "svgzBase64": "H4sIAAAAAAAAA..."
    },
    {
      "blockId": "blk-3",
      "type": "paragraph",
      "startLine": 153,
      "endLine": 154,
      "text": "Notes from architecture review: keep in-flight strokes uncompressed as XML fragments and commit full .svgz on debounce."
    }
  ],
  "subheadings": []
}
```

---

## 3. JSON-RPC 2.0 Methods (Client → Emacs)

### 3.1 Session Handshake, Presence & Node Discovery
- **`session.hello`**
  - Params: `{ "clientName": "Pixel Tablet", "version": "0.2.0", "protocolVersion": 2, "token": "..." }`
  - Result:
    ```json
    {
      "emacsVersion": "29.3",
      "orgVersion": "9.6",
      "imageDir": "./writenotes",
      "activeNodeId": "file:/home/user/org/tasks.org::id:...",
      "theme": { "isDark": true, "bg": "#292b2e", "fg": "#b2b2b2" },
      "protocolVersion": 2,
      "capabilities": [
        "ink.commit.etag",
        "ink.commit.dedupe",
        "ink.history",
        "ink.revert",
        "ink.resolveConflict",
        "auth.ratelimit",
        "ink.get",
        "ink.recognizeSvg",
        "ink.saveAudio",
        "node.insertParagraph",
        "node.insertChecklist"
      ]
    }
    ```
- **`presence.list`**
  - Params: `{}`
  - Result: `{ "clients": [ { "id": "...", "name": "Pixel Tablet", "node": "file:..." } ] }`
- **`node.list`**
  - Params: `{ "filter": "pushed_history" | "buffer_outline" | "agenda" | "search", "query": "", "date": "YYYY-MM-DD" }`
  - Result: `{ "nodes": [ OrgNodeSummary, ... ] }`
- **`node.get`**
  - Params: `{ "nodeId": "..." }`
  - Result: `OrgNodeSnapshot`
- **`node.create`**
  - Params: `{ "parentId": "optional", "mode": "child" | "sibling" | "capture", "title": "...", "todoKeyword": "TODO", "tags": ["..."], "createSketch": false }`
  - Result: `OrgNodeSnapshot`

### 3.2 Line-Based Org Node Mutations
All node mutation RPCs return the updated `OrgNodeSnapshot` and broadcast `emacs.nodeModified` to co-viewing peers on the same node:

- **`node.updateHeader`**
  - Params: `{ "nodeId": "...", "todoKeyword": "NEXT", "priority": "A", "title": "...", "tags": ["design"], "scheduled": "2026-11-03", "deadline": null }`
- **`node.setProperty`**
  - Params: `{ "nodeId": "...", "key": "Effort", "value": "0:30" }`
- **`node.insertParagraph`** *(capability `node.insertParagraph`)*
  - Params: `{ "nodeId": "...", "afterLine": 151, "text": "New paragraph text" }` (`afterLine` optional: `0` inserts at top of body, `> 0` inserts after that line, omitted appends at end of heading body before child subheadings)
- **`node.updateParagraph`**
  - Params: `{ "nodeId": "...", "startLine": 153, "endLine": 154, "oldText": "optional", "text": "Updated paragraph text" }`
- **`node.insertChecklist`** *(capability `node.insertChecklist`)*
  - Params: `{ "nodeId": "...", "afterLine": 151, "text": "First checklist item" }` (inserts `- [ ] <text>` after `afterLine` or at end of heading body before child subheadings)
- **`node.toggleCheckbox`**
  - Params: `{ "nodeId": "...", "line": 147, "state": "checked" | "partial" | "unchecked", "itemText": "optional" }`
  - `itemText` *(capability `checklist.itemText`)*: the item's current text. The item nearest `line` with exactly that text is used; if there is none the call fails with `-32602` and changes nothing. Send it for toggle, update and delete, since line numbers may be out of date.
- **`node.addChecklistItem`**
  - Params: `{ "nodeId": "...", "afterLine": 149, "text": "Verify librsvg inline refresh" }`
- **`node.updateChecklistItem`**
  - Params: `{ "nodeId": "...", "line": 147, "text": "...", "state": "checked", "action": "indent" | "outdent" | "moveUp" | "moveDown", "itemText": "optional" }`
- **`node.deleteChecklistItem`**
  - Params: `{ "nodeId": "...", "line": 149, "itemText": "optional" }`
- **`node.updateTableCell`**
  - Params: `{ "nodeId": "...", "startLine": 160, "row": 1, "col": 1, "value": "Updated" }`
- **`node.executeCodeBlock`**
  - Params: `{ "nodeId": "...", "startLine": 156 }` (honors `org-confirm-babel-evaluate`; pressing `C-g` returns error `-32002`)
- **`node.clockIn` / `node.clockOut`**
  - Params: `{ "nodeId": "...", "effort": "optional (clockIn)" }`
- **`node.insertOcrText`**
  - Params: `{ "nodeId": "...", "fileName": "optional.svgz", "mode": "paragraph" | "checklist", "text": "..." }`
- **`node.flagFlashcard`**
  - Params: `{ "nodeId": "...", "flagged": true | false }` (sets `:drill:` tag on when `true`, off when `false`, or toggles when `flagged` is omitted)
  - Result: `{ "success": true, "flagged": true, "nodeId": "...", "tag": "drill" }`

**Resending edits** *(capability `mutation.dedupe`)*: any `node.*` edit may carry a unique `mutationId` string. If the connection drops before the reply, resend it with the same id: the server applies it once and answers a repeat with the node as it is now. The server remembers the last 500 ids until Emacs exits.

### 3.3 Ink Canvas, Gallery, OCR & Audio RPCs
All sketch filenames must be bare `.svgz` names confined to `org-writenotes-image-dir` (or the Org file's directory for existing links).

- **`node.insertInkBlock`**
  - Params: `{ "nodeId": "...", "afterLine": 149, "width": 1200, "height": 600, "xRuling": 40, "yRuling": 40, "fileName": "optional.svgz" }` (also supports `splitStartLine`, `splitEndLine`, `textBefore`, `textAfter`)
  - Result: `OrgNodeSnapshot`
- **`node.deleteInkBlock`**
  - Params: `{ "nodeId": "...", "fileName": "sketch.svgz", "linkText": "optional", "deleteFile": true }`
  - Result: `OrgNodeSnapshot`
- **`ink.get`** *(capability `ink.get`)*
  - Params: `{ "nodeId": "optional", "fileName": "sketch.svgz" }`
  - Result: `{ "fileName": "sketch.svgz", "svgzBase64": "H4sI...", "etag": "e5b8c2a1...", "width": 1200, "height": 600 }`
- **`ink.delta`**
  - Params: `{ "nodeId": "...", "fileName": "sketch.svgz", "op": "stroke_add", "strokeId": "s_104", "pathXml": "<path id=\"s_104\" d=\"M 120 80 L 160 84\"/>", "canvasWidth": 1200, "canvasHeight": 800 }`
  - Validates `pathXml` is a single `<path .../>` or `<path ...></path>` element free of `<!`, `<script`, `<foreignObject`, and `href=` / `xlink:href`.
  - Result: `{ "ok": true, "strokeId": "s_104" }`
- **`ink.laser`**
  - Params: `{ "nodeId": "...", "x": 100, "y": 200 }`
  - Result: `{ "ok": true }`
- **`ink.commit`** *(capabilities `ink.commit.etag`, `ink.commit.dedupe`)*
  - Params: `{ "nodeId": "...", "fileName": "sketch.svgz", "baseEtag": "optional", "svgzBase64": "H4sI...", "ocrText": "optional", "strictEtag": true, "conflictFile": "optional" }`
  - `strictEtag` *(capability `ink.commit.strictEtag`)*: report a conflict whenever `baseEtag` differs from the file, even if the server already pushed the newer version to this client.
  - `conflictFile` *(capability `ink.commit.conflictFile`)*: the basename of the `savedPath` returned by an earlier conflicting commit. While that conflict is unresolved the commit updates this copy, leaves the sketch itself alone, and again returns `"conflict": true`. If the copy is gone, a new conflict copy is made unless the bytes equal the sketch.
  - Result: `{ "savedPath": "/.../sketch.svgz", "bytesWritten": 6412, "etag": "...", "unchanged": false, "conflict": false }`
- **`ink.history` / `ink.revert`** *(capabilities `ink.history`, `ink.revert`)*
  - `ink.history` Params: `{ "nodeId": "...", "fileName": "sketch.svgz" }` → `{ "snapshots": ["sketch.svgz.20261102T153000123"] }`
  - `ink.revert` Params: `{ "nodeId": "...", "fileName": "sketch.svgz", "snapshot": "..." }` → `{ "svgzBase64": "...", "etag": "..." }`
- **`ink.conflictInfo` / `ink.resolveConflict`** *(capability `ink.resolveConflict`)*
  - `ink.conflictInfo` Params: `{ "nodeId": "...", "fileName": "sketch.svgz", "conflictFile": "optional" }` → `{ "fileName", "conflictFile", "conflictCount", "emacsSvgzBase64", "tabletSvgzBase64", "etag" }`
  - `ink.resolveConflict` Params: `{ "nodeId": "...", "fileName": "sketch.svgz", "choice": "emacs" | "tablet" | "merged", "svgzBase64": "optional" }` → `{ "svgzBase64", "etag", "remainingConflicts" }`
- **`ink.recognizeSvg`** *(capability `ink.recognizeSvg`)*
  - Params: `{ "svgXml": "<svg ...>...</svg>" }` or `{ "svgzBase64": "H4sI..." }`
  - Runs handwriting recognition via the persistent warm `recognize.py --serve` TrOCR daemon (returns `-32003` when the local TrOCR helper venv is not installed).
  - Result: `{ "text": "Line 1\nLine 2", "lines": ["Line 1", "Line 2"] }`
- **`ink.saveAudio`** *(capability `ink.saveAudio`)*
  - Params: `{ "nodeId": "optional", "fileName": "sketch.svgz", "audioFileName": "clip-1.m4a", "audioBase64": "...", "sessionsJson": "optional" }`
  - Atomically writes sanitized `.m4a` or `.wav` audio and optional `<sketchBase>.sessions.json` inside `<imageDir>/.audio/`.
  - Result: `{ "ok": true, "savedPath": "/.../writenotes/.audio/clip-1.m4a" }`
- **`sketch.listGallery`**
  - Params: `{ "omitBytes": true }` (optional; when `omitBytes` is truthy, `svgzBase64` is `""` for fast gallery listing and full bytes can be fetched on demand via `ink.get`)
  - Result:
    ```json
    {
      "sketches": [
        {
          "fileName": "sketch.svgz",
          "filePath": "/home/user/org/writenotes/sketch.svgz",
          "nodeId": "file:/home/user/org/tasks.org::id:...",
          "nodeTitle": "Architecture Notes",
          "orgFile": "/home/user/org/tasks.org",
          "ocrText": "Recognized drawer text",
          "etag": "e5b8c2a1...",
          "modifiedTime": "2026-11-02 15:30",
          "width": 1200,
          "height": 600,
          "svgzBase64": ""
        }
      ]
    }
    ```

---

## 4. Server Push Notifications (Emacs → Client)

- **`emacs.focusNode`** — Sent when the user pushes a heading (`M-x org-writenotes-push-node`), connects a client, or moves across headings in `org-writenotes-follow-mode`. Params: `OrgNodeSnapshot`.
- **`emacs.nodeModified`** — Sent to clients watching a node when its Org subtree or linked `.svgz` changes in Emacs or via another connected client. Params: `OrgNodeSnapshot`.
- **`emacs.zoomInkBlock`** — Sent by `M-x org-writenotes-open-sketch-at-point` (or opening a `.svgz` link in Org) to open a specific sketch full-screen on the tablet. Params: `{ "nodeId": "...", "fileName": "sketch.svgz", "snapshot": OrgNodeSnapshot }`.
- **`emacs.themeChanged`** — Broadcast when Emacs switches light/dark themes so companion UIs and paper palettes stay synchronized. Params: `{ "isDark": true, "bg": "#292b2e", "fg": "#b2b2b2", ... }`.
- **`presence.update`** — Broadcast whenever connected clients authenticate, switch nodes, or disconnect. Params: `{ "clients": [ { "id": "...", "name": "...", "node": "..." } ] }`.
- **`ink.delta`** — Relayed to co-viewing peers on the same `nodeId` for live multi-tablet ink preview.

---

## 5. JSON-RPC Error Codes

| Code | Constant | Meaning |
| :--- | :--- | :--- |
| `-32601` | `org-writenotes-rpc-method-not-found` | Unknown JSON-RPC method name. |
| `-32602` | `org-writenotes-rpc-invalid-params` | Invalid parameters (non-absolute/non-Org `nodeId`, non-`.svgz` filename, path traversal, unsafe `pathXml`, bad audio extension). |
| `-32603` | `org-writenotes-rpc-internal-error` | Unhandled server or runtime execution error. |
| `-32001` | `org-writenotes-rpc-unauthenticated` | Missing `session.hello`, invalid session token, or rate-limited authentication failure. |
| `-32002` | `org-writenotes-rpc-cancelled` | Operation cancelled interactively in Emacs (`C-g` / `quit`, e.g. declining `org-confirm-babel-evaluate`). |
| `-32003` | `org-writenotes-rpc-unavailable` | Optional local helper unavailable or timed out (e.g. `"Local TrOCR helper is not installed"` in `ink.recognizeSvg`). |
