;;; org-writenotes-server.el --- Org-WriteNotes: WebSocket server, JSON-RPC dispatch and ADB tunnel -*- lexical-binding: t; -*-

;;; Commentary:

;; Accepts tablet connections, performs the WebSocket handshake,
;; dispatches JSON-RPC requests, and keeps the `adb reverse' tunnel up.

;;; Code:

(require 'org-writenotes-core)
(require 'org-writenotes-theme)
(require 'org-writenotes-parse)
(require 'org-writenotes-ws)
(require 'org-writenotes-ocr)
(require 'org-writenotes-handlers)

(defcustom org-writenotes-adb-watchdog-interval 10
  "Seconds between checks that keep `adb reverse' up while no client is connected.
Set to nil to disable periodic ADB tunnel maintenance."
  :type '(choice integer (const nil))
  :group 'org-writenotes)

(defvar org-writenotes--adb-watchdog-timer nil
  "Timer that keeps `adb reverse' active while waiting for a tablet to connect.")

(defvar org-writenotes--adb-proc nil
  "In-flight async process for `adb reverse'.")

(defun org-writenotes--handle-message (proc text)
  "Dispatch the complete JSON-RPC message TEXT received on PROC."
  (let ((org-writenotes--rpc-json-cache (cons nil nil)))
    (org-writenotes--dispatch-rpc proc text)))

(defun org-writenotes--greet-client (proc)
  "Announce newly authenticated PROC and push the active node to it.
Runs from a timer just after `session.hello' has been answered, so the
hello reply reaches the client before the first `emacs.focusNode'."
  (when (process-live-p proc)
    (message "[Org-WriteNotes] Tablet connected!"))
  (when (and org-writenotes--active-node-id (process-live-p proc))
    (let ((loc (org-writenotes--locate-node org-writenotes--active-node-id)))
      (when loc
        (org-writenotes--with-node loc
          (org-writenotes--ws-send-json
           proc
           `(:jsonrpc "2.0"
             :method "emacs.focusNode"
             :params ,(org-writenotes--parse-subtree-at-point))))))))

(defun org-writenotes--handle-session-hello (params)
  "Authenticate the calling client with PARAMS and describe this Emacs."
  (let* ((proc org-writenotes--in-rpc-client)
         (token (alist-get 'token params))
         (valid-token-p (and (stringp org-writenotes--session-token)
                             (not (string-empty-p org-writenotes--session-token))
                             (stringp token)
                             (equal token org-writenotes--session-token))))
    (when (and (org-writenotes--token-required-p proc)
               (not valid-token-p))
      (org-writenotes--rpc-error org-writenotes-rpc-unauthenticated
                                 "Authentication failed: invalid session token"))
    (when (processp proc)
      (process-put proc :authed t)
      (process-put proc :authed-without-token (not valid-token-p))
      (cl-pushnew proc org-writenotes--clients)
      (when (and org-writenotes--active-node-id
                 (not (process-get proc 'active-node)))
        (process-put proc 'active-node org-writenotes--active-node-id))
      (run-at-time 0 nil #'org-writenotes--greet-client proc))
    `(:emacsVersion ,emacs-version
      :orgVersion ,(org-version)
      :imageDir ,org-writenotes-image-dir
      :activeNodeId ,(or org-writenotes--active-node-id :null)
      :theme ,(org-writenotes--current-theme-payload))))

(defun org-writenotes--handle-node-list (params)
  "Return node summaries matching the filter, query and date in PARAMS."
  `(:nodes ,(org-writenotes--collect-node-summaries
             (alist-get 'filter params)
             (alist-get 'query params)
             (alist-get 'date params))))

(defun org-writenotes--handle-node-get (params)
  "Return the serialized node named by PARAMS, or the active node."
  (let* ((proc org-writenotes--in-rpc-client)
         (nid (or (alist-get 'nodeId params) org-writenotes--active-node-id))
         (loc (org-writenotes--locate-node nid)))
    (when (and (processp proc) (stringp nid))
      (process-put proc 'active-node nid))
    (if loc
        (org-writenotes--with-node loc
          (org-writenotes--parse-subtree-at-point))
      (error "Could not locate Org node: %s" nid))))

(defvar org-writenotes-rpc-methods
  '(("session.hello"            . org-writenotes--handle-session-hello)
    ("node.create"              . org-writenotes--handle-create-node)
    ("node.list"                . org-writenotes--handle-node-list)
    ("node.get"                 . org-writenotes--handle-node-get)
    ("node.toggleCheckbox"      . org-writenotes--handle-toggle-checkbox)
    ("node.addChecklistItem"    . org-writenotes--handle-add-checklist-item)
    ("node.updateChecklistItem" . org-writenotes--handle-update-checklist-item)
    ("node.deleteChecklistItem" . org-writenotes--handle-delete-checklist-item)
    ("node.executeCodeBlock"    . org-writenotes--handle-execute-code-block)
    ("node.updateTableCell"     . org-writenotes--handle-update-table-cell)
    ("node.clockIn"             . org-writenotes--handle-clock-in)
    ("node.clockOut"            . org-writenotes--handle-clock-out)
    ("node.insertOcrText"       . org-writenotes--handle-insert-ocr-text)
    ("sketch.listGallery"       . org-writenotes--handle-list-gallery)
    ("node.updateHeader"        . org-writenotes--handle-update-header)
    ("node.insertParagraph"     . org-writenotes--handle-insert-paragraph)
    ("node.insertChecklist"     . org-writenotes--handle-insert-checklist)
    ("node.updateParagraph"     . org-writenotes--handle-update-paragraph)
    ("node.setProperty"         . org-writenotes--handle-set-property)
    ("node.insertInkBlock"      . org-writenotes--handle-insert-ink-block)
    ("node.deleteInkBlock"      . org-writenotes--handle-delete-ink-block)
    ("ink.get"                  . org-writenotes--handle-ink-get)
    ("ink.recognizeSvg"         . org-writenotes--handle-recognize-svg)
    ("ink.delta"                . org-writenotes--handle-ink-delta)
    ("ink.laser"                . org-writenotes--handle-ink-laser)
    ("ink.commit"               . org-writenotes--handle-ink-commit))
  "Alist mapping each JSON-RPC method name to its handler.
A handler is called with the request's params alist, while
`org-writenotes--in-rpc-client' is bound to the calling client, and
returns the result plist.  Add methods with
`org-writenotes-register-rpc-method'.")

(defun org-writenotes--handle-ink-laser (_params)
  "Acknowledge a laser-pointer stroke; nothing is stored."
  '(:ok t))

(defun org-writenotes-register-rpc-method (method handler)
  "Make JSON-RPC METHOD call HANDLER, replacing any existing handler."
  (setf (alist-get method org-writenotes-rpc-methods nil nil #'equal) handler))

(defconst org-writenotes--applied-mutations-max 500
  "How many recent mutation ids to remember.")

(defvar org-writenotes--applied-mutations nil
  "Alist of recently applied `mutationId's, newest first.
Each value is the id of the node the mutation returned, or the result
itself when it was not a node.")

(defun org-writenotes--call-handler-once (handler params)
  "Call HANDLER with PARAMS, unless their `mutationId' was already applied.
A client resends an edit when the connection drops before the reply
arrives.  Such a repeat changes nothing and returns the node as it is now."
  (let* ((mutation-id (and (listp params) (alist-get 'mutationId params)))
         (seen (and (stringp mutation-id)
                    (assoc mutation-id org-writenotes--applied-mutations))))
    (cond
     ((and seen (stringp (cdr seen)))
      (org-writenotes--handle-node-get `((nodeId . ,(cdr seen)))))
     (seen (cdr seen))
     (t
      (let ((result (funcall handler params)))
        (when (stringp mutation-id)
          (push (cons mutation-id
                      (or (and (listp result) (plist-member result :blocks)
                               (plist-get result :nodeId))
                          result))
                org-writenotes--applied-mutations)
          (when (> (length org-writenotes--applied-mutations)
                   org-writenotes--applied-mutations-max)
            (setcdr (nthcdr (1- org-writenotes--applied-mutations-max)
                            org-writenotes--applied-mutations)
                    nil)))
        result)))))

(defun org-writenotes--dispatch-rpc (proc msg-text)
  "Handle an incoming JSON-RPC 2.0 request MSG-TEXT from client PROC."
  (let ((org-writenotes--in-rpc-client proc)
        req-id)
    (condition-case err
        (let* ((req (org-writenotes--read-rpc-json msg-text))
               (id (alist-get 'id req))
               (method (alist-get 'method req))
               (params (alist-get 'params req))
               (param-node (and (listp params) (alist-get 'nodeId params)))
               (result nil))
          (setq req-id id)
          (unless (or (equal method "session.hello")
                      (and (process-get proc :authed)
                           (not (and (org-writenotes--token-required-p proc)
                                     (process-get proc :authed-without-token)))))
            (when (and (processp proc) (process-get proc :authed-without-token))
              (process-put proc :authed nil))
            (org-writenotes--rpc-error org-writenotes-rpc-unauthenticated
                                       "Not authenticated: send session.hello first"))
          (when (and (processp proc) (stringp param-node))
            (process-put proc 'active-node param-node))
          (setq result
                (let ((handler (cdr (assoc method org-writenotes-rpc-methods))))
                  (unless handler
                    (org-writenotes--rpc-error org-writenotes-rpc-method-not-found
                                               "Unknown JSON-RPC method: %s" method))
                  (org-writenotes--call-handler-once handler params)))
          (when id
            (org-writenotes--ws-send-json
             proc
             `(:jsonrpc "2.0" :id ,id :result ,result)))
          (when (and (listp result)
                     (not (equal method "node.get"))
                     (stringp (plist-get result :nodeId))
                     (plist-member result :blocks))
            (let ((res-nid (plist-get result :nodeId)))
              (when (processp proc)
                (process-put proc 'active-node res-nid))
              (org-writenotes--broadcast-to-node-peers
               "emacs.nodeModified" result res-nid proc)
              (when (and (equal method "node.create")
                         (stringp (alist-get 'parentId params)))
                (org-writenotes--notify-node-peers
                 (alist-get 'parentId params) proc)))))
      (quit
       (let ((inhibit-quit t)
             (err-obj `(:code ,org-writenotes-rpc-cancelled
                        :message "Cancelled in Emacs")))
         (setq quit-flag nil)
         (message "[Org-WriteNotes] RPC Cancelled in Emacs")
         (when req-id
           (org-writenotes--ws-send-json
            proc
            `(:jsonrpc "2.0" :id ,req-id :error ,err-obj)))))
      (error
       (let ((inhibit-quit t)
             (err-obj (org-writenotes--rpc-error-object err)))
         (message "[Org-WriteNotes] RPC Error: %s" (plist-get err-obj :message))
         (when req-id
           (org-writenotes--ws-send-json
            proc
            `(:jsonrpc "2.0" :id ,req-id :error ,err-obj))))))))

(defun org-writenotes--client-filter (proc chunk)
  "Network filter for WebSocket handshake and frame decoding on PROC.
CHUNK is the newly received data.  Incoming chunks are queued until the
current frame is complete, so large frames are joined once, not per chunk."
  (process-put proc :last-rx (float-time))
  (let* ((chunk (org-writenotes--unibyte chunk))
         (pending (process-get proc :recv-chunks))
         (total (+ (or (process-get proc :recv-len) 0) (length chunk)))
         (need (process-get proc :recv-need)))
    (if (and need (< total need))
        (progn (process-put proc :recv-chunks (cons chunk pending))
               (process-put proc :recv-len total))
      (org-writenotes--client-process-buffer
       proc (apply #'concat (nreverse (cons chunk pending)))))))

(defun org-writenotes--client-process-buffer (proc buf)
  "Handshake and decode frames from BUF received on PROC.
Any incomplete remainder stays queued."
  (progn
    (when (not (process-get proc :ws-upgraded))
      ;; Perform HTTP Upgrade -> WebSocket Handshake
      (when (string-match "\r\n\r\n" buf)
        (let* ((headers-end (match-end 0))
               (headers (substring buf 0 headers-end))
               (rest (substring buf headers-end)))
          (if (and (org-writenotes--handshake-origin-allowed-p headers)
                   (let ((case-fold-search t))
                     (string-match "Sec-WebSocket-Key:\\s-*\\([^\r\n]+\\)" headers)))
              (let* ((key (match-string 1 headers))
                     (accept (org-writenotes--ws-accept-key key))
                     (resp (concat
                            "HTTP/1.1 101 Switching Protocols\r\n"
                            "Upgrade: websocket\r\n"
                            "Connection: Upgrade\r\n"
                            (format "Sec-WebSocket-Accept: %s\r\n\r\n" accept))))
                (process-put proc :ws-upgraded t)
                (setq buf (org-writenotes--unibyte rest))
                (process-send-string proc resp))
            (delete-process proc))))
      (when (and (not (process-get proc :ws-upgraded)) (> (length buf) 16384))
        (delete-process proc)))
    ;; Decode RFC 6455 frames once upgraded (including fragmented frames)
    (when (and (process-live-p proc) (process-get proc :ws-upgraded))
      (let ((continue t))
        (while continue
          (let ((decoded (org-writenotes--ws-try-decode-frame buf)))
            (cond
             ((not decoded)
              (setq continue nil))
             ((or (eq decoded 'too-large)
                  ;; RFC 6455 5.1: a server must close on an unmasked client frame.
                  (not (nth 4 decoded)))
              (unless (eq decoded 'too-large)
                (message "[Org-WriteNotes] Closing %s: client sent an unmasked frame"
                         (process-name proc)))
              (setq org-writenotes--clients (delq proc org-writenotes--clients))
              (delete-process proc)
              (setq continue nil))
             (t
              (let ((opcode (nth 0 decoded))
                    (payload (nth 1 decoded))
                    (rem (nth 2 decoded))
                    (fin (nth 3 decoded)))
                (setq buf (org-writenotes--unibyte rem))
                (cond
                 ((= opcode 1) ;; Text frame
                  (if fin
                      (progn
                        (process-put proc :ws-frag-opcode nil)
                        (process-put proc :ws-frag-chunks nil)
                        (process-put proc :ws-frag-len 0)
                        (org-writenotes--handle-message proc payload))
                    (process-put proc :ws-frag-opcode 1)
                    (process-put proc :ws-frag-chunks (list payload))
                    (process-put proc :ws-frag-len (length payload))))
                 ((= opcode 2) ;; Binary frame
                  (if fin
                      (progn
                        (process-put proc :ws-frag-opcode nil)
                        (process-put proc :ws-frag-chunks nil)
                        (process-put proc :ws-frag-len 0)
                        ;; The protocol is JSON text; say so once per client.
                        (unless (process-get proc :warned-binary)
                          (process-put proc :warned-binary t)
                          (message "[Org-WriteNotes] Ignored %d-byte binary frame from %s (expected JSON text)"
                                   (length payload) (process-name proc))))
                    (process-put proc :ws-frag-opcode 2)
                    (process-put proc :ws-frag-chunks (list payload))
                    (process-put proc :ws-frag-len (length payload))))
                 ((= opcode 0) ;; Continuation frame
                  (let ((frag-op (process-get proc :ws-frag-opcode)))
                    (when frag-op
                      (let ((new-len (+ (or (process-get proc :ws-frag-len) 0)
                                        (length payload))))
                        (if (> new-len org-writenotes--ws-max-frame-bytes)
                            (progn
                              (process-put proc :ws-frag-opcode nil)
                              (process-put proc :ws-frag-chunks nil)
                              (process-put proc :ws-frag-len 0)
                              (setq org-writenotes--clients (delq proc org-writenotes--clients))
                              (delete-process proc)
                              (setq continue nil))
                          (let ((chunks (cons payload (process-get proc :ws-frag-chunks))))
                            (if fin
                                (let ((full (apply #'concat (nreverse chunks))))
                                  (process-put proc :ws-frag-opcode nil)
                                  (process-put proc :ws-frag-chunks nil)
                                  (process-put proc :ws-frag-len 0)
                                  (when (= frag-op 1)
                                    (org-writenotes--handle-message
                                     proc (decode-coding-string full 'utf-8))))
                              (process-put proc :ws-frag-chunks chunks)
                              (process-put proc :ws-frag-len new-len))))))))
                 ((= opcode 8) ;; Close frame
                  (setq org-writenotes--clients (delq proc org-writenotes--clients))
                  (ignore-errors (process-send-string proc (unibyte-string #x88 0)))
                  (delete-process proc)
                  (setq continue nil))
                 ((= opcode 9) ;; Ping -> Pong (echo unibyte payload, max 125 bytes per RFC 6455)
                  (let* ((raw-pong (org-writenotes--unibyte payload))
                         (pong-bytes (if (> (length raw-pong) 125)
                                         (substring raw-pong 0 125)
                                       raw-pong))
                         (pong-len (length pong-bytes)))
                    (process-send-string
                     proc
                     (concat (unibyte-string #x8a pong-len) pong-bytes))))))))))))
    (when (process-live-p proc)
      (let ((need (and (process-get proc :ws-upgraded)
                       (org-writenotes--ws-frame-needed buf))))
        (if (and need (> need org-writenotes--ws-max-frame-bytes))
            (delete-process proc)
          (process-put proc :recv-chunks (and (> (length buf) 0) (list buf)))
          (process-put proc :recv-len (length buf))
          (process-put proc :recv-need need))))))

(defun org-writenotes--client-sentinel (proc event)
  "Clean up disconnected client PROC on EVENT."
  (when (string-match-p "\\(deleted\\|connection broken\\|closed\\)" event)
    (setq org-writenotes--clients (delq proc org-writenotes--clients))
    (message "[Org-WriteNotes] Tablet disconnected.")))

(defcustom org-writenotes-adb-timeout 15
  "Seconds to wait for a single `adb reverse' run before killing it.
A hung adb (for example, a client/server version mismatch) would otherwise
block every later attempt.  Set to nil to disable the timeout."
  :type '(choice integer (const nil))
  :group 'org-writenotes)

(defvar org-writenotes--adb-timeout-streak 0
  "Number of consecutive `adb reverse' runs killed for exceeding the timeout.
Reset to 0 when a run exits on its own.")

(defun org-writenotes--adb-timeout-active-p ()
  "Return non-nil when `org-writenotes-adb-timeout' is a positive integer."
  (and (integerp org-writenotes-adb-timeout)
       (> org-writenotes-adb-timeout 0)))

(defun org-writenotes--adb-proc-stale-p (proc)
  "Return non-nil when live PROC has outlived `org-writenotes-adb-timeout'.
A process with no recorded start time (e.g. one started before this code
was loaded) counts as stale, since nothing else would ever kill it."
  (and (org-writenotes--adb-timeout-active-p)
       (let ((started (process-get proc :org-writenotes-start)))
         (or (null started)
             (> (float-time (time-since started)) org-writenotes-adb-timeout)))))

(defun org-writenotes--adb-reverse-timed-out (proc)
  "Kill PROC, the `adb reverse' run that exceeded its timeout.
The process sentinel reports the timeout."
  (when (process-live-p proc)
    (process-put proc :org-writenotes-timed-out t)
    (delete-process proc)))

(defun org-writenotes--adb-reverse-sentinel (proc _event)
  "Clean up after the `adb reverse' run PROC and report its outcome."
  (when (memq (process-status proc) '(exit signal))
    (let ((timer (process-get proc :org-writenotes-timer)))
      (when (timerp timer) (cancel-timer timer)))
    (let ((verbose (process-get proc :org-writenotes-verbose)))
      (cond
       ((process-get proc :org-writenotes-timed-out)
        (setq org-writenotes--adb-timeout-streak
              (1+ org-writenotes--adb-timeout-streak))
        ;; The watchdog retries every few seconds; only report the first
        ;; timeout of a streak unless the user asked for feedback.
        (when (or verbose (= org-writenotes--adb-timeout-streak 1))
          (message "[Org-WriteNotes] `adb reverse' hung for %d s and was killed; retrying.  \
If this repeats, the adb server may be stuck: try `adb kill-server'."
                   org-writenotes-adb-timeout)))
       (t
        (setq org-writenotes--adb-timeout-streak 0)
        (when verbose
          (if (and (eq (process-status proc) 'exit)
                   (= (process-exit-status proc) 0))
              (message "[Org-WriteNotes] ADB USB tunnel ready on localhost:%d!"
                       org-writenotes-port)
            (message "[Org-WriteNotes] Server running on port %d; `adb reverse' failed \
(%s %s; no authorized USB device?).  Will keep retrying."
                     org-writenotes-port (process-status proc)
                     (process-exit-status proc)))))))))

(defun org-writenotes--ensure-adb-reverse-async (&optional verbose)
  "Asynchronously run `adb reverse tcp:PORT tcp:PORT' without blocking Emacs.
A run that hangs is killed after `org-writenotes-adb-timeout' seconds, so
the next call (for example, the watchdog tick) can retry.
When VERBOSE is non-nil, report the outcome."
  (let ((old org-writenotes--adb-proc))
    (when (and old (process-live-p old) (org-writenotes--adb-proc-stale-p old))
      (org-writenotes--adb-reverse-timed-out old)))
  (when (and org-writenotes-adb-executable
             (not (and org-writenotes--adb-proc
                       (process-live-p org-writenotes--adb-proc))))
    (let ((port-spec (format "tcp:%d" org-writenotes-port)))
      (condition-case err
          (let ((proc
                 (make-process
                  :name "org-writenotes-adb-reverse"
                  :command (list org-writenotes-adb-executable "reverse" port-spec port-spec)
                  :noquery t
                  :sentinel #'org-writenotes--adb-reverse-sentinel)))
            (process-put proc :org-writenotes-start (current-time))
            (process-put proc :org-writenotes-verbose verbose)
            (when (org-writenotes--adb-timeout-active-p)
              (process-put proc :org-writenotes-timer
                           (run-with-timer org-writenotes-adb-timeout nil
                                           #'org-writenotes--adb-reverse-timed-out
                                           proc)))
            (setq org-writenotes--adb-proc proc))
        (error
         (when verbose
           (message "[Org-WriteNotes] Could not run adb (%s): %s"
                    org-writenotes-adb-executable (error-message-string err))))))))

(defcustom org-writenotes-client-idle-timeout 45
  "Seconds without any data from a tablet before its connection is dropped.
After half this time the server sends a WebSocket ping, which a live client
answers with a pong.  A dead `adb reverse' tunnel can leave a socket open
that never delivers data; dropping it lets the watchdog rebuild the tunnel.
Checked on each `org-writenotes-adb-watchdog-interval' tick.  Set to nil to
disable."
  :type '(choice integer (const nil))
  :group 'org-writenotes)

(defun org-writenotes--reap-idle-clients ()
  "Ping quiet clients; drop those idle past the client idle timeout.
See `org-writenotes-client-idle-timeout'."
  (when (and (integerp org-writenotes-client-idle-timeout)
             (> org-writenotes-client-idle-timeout 0))
    (let ((now (float-time)))
      (dolist (proc org-writenotes--clients)
        (when (and (process-live-p proc) (process-get proc :ws-upgraded))
          (unless (process-get proc :last-rx)
            (process-put proc :last-rx now))
          (let ((idle (- now (process-get proc :last-rx))))
            (cond
             ((> idle org-writenotes-client-idle-timeout)
              (message "[Org-WriteNotes] %s sent nothing for %d s; dropping it."
                       (process-name proc) (round idle))
              (setq org-writenotes--clients (delq proc org-writenotes--clients))
              (delete-process proc))
             ((> idle (/ org-writenotes-client-idle-timeout 2.0))
              ;; Unmasked, empty ping frame (FIN + opcode 9).
              (ignore-errors
                (process-send-string proc (unibyte-string #x89 0)))))))))))

(defun org-writenotes--adb-watchdog-tick ()
  "Keep `adb reverse' active while the server is up and no client is connected.
Drops clients that stopped responding first, so a dead tunnel is rebuilt."
  (org-writenotes--reap-idle-clients)
  (setq org-writenotes--clients
        (cl-remove-if-not #'process-live-p org-writenotes--clients))
  (when (and org-writenotes--server-proc
             (process-live-p org-writenotes--server-proc)
             (null org-writenotes--clients))
    (org-writenotes--ensure-adb-reverse-async nil)))

(defun org-writenotes--start-adb-watchdog ()
  "Start the periodic ADB reverse tunnel watchdog timer."
  (when (timerp org-writenotes--adb-watchdog-timer)
    (cancel-timer org-writenotes--adb-watchdog-timer))
  (when (and (integerp org-writenotes-adb-watchdog-interval)
             (> org-writenotes-adb-watchdog-interval 0))
    (setq org-writenotes--adb-watchdog-timer
          (run-with-timer 2 org-writenotes-adb-watchdog-interval
                          #'org-writenotes--adb-watchdog-tick))))

(defun org-writenotes--detect-lan-ip ()
  "Return the first non-loopback IPv4 address of `network-interface-list', or nil."
  (when (fboundp 'network-interface-list)
    (cl-loop for (_name . addr) in (ignore-errors (network-interface-list))
             when (and (vectorp addr)
                       (= (length addr) 5)
                       (not (= (aref addr 0) 127))
                       (not (= (aref addr 0) 0)))
             return (format "%d.%d.%d.%d"
                            (aref addr 0) (aref addr 1)
                            (aref addr 2) (aref addr 3)))))

(provide 'org-writenotes-server)
;;; org-writenotes-server.el ends here
