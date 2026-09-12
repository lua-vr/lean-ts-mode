;;; lean-ts-math.el --- Math previews for Verso docstrings -*- lexical-binding: t -*-

;; Author: Lua <me@lua.blog.br>
;; Version: 0.1
;; Package-Requires: ((emacs "31.1"))
;; Keywords: languages, tex

;;; Commentary:

;; `lean-ts-math-mode' shows the math ($`...` and $$`...`) of Verso
;; doc comments as images and shows the source while point is on it.
;; Edited fragments are re-rendered when point leaves them.
;;
;; Rendering is done by a backend, see `lean-ts-math-define-backend'.
;; The `org' backend (lean-ts-math-org.el) uses `org-latex-preview'.

;;; Code:

(require 'treesit)
(require 'seq)

(defgroup lean-ts-math nil
  "Math previews for Verso docstrings."
  :group 'lean-ts)

(defcustom lean-ts-math-backend 'org
  "Backend used by `lean-ts-math-mode'.
A backend NAME is registered with `lean-ts-math-define-backend', or
by the library lean-ts-math-NAME, loaded on demand."
  :type 'symbol)

(defcustom lean-ts-math-center-display t
  "Non-nil means center the images of display math."
  :type 'boolean)

(defcustom lean-ts-math-display-own-line t
  "Non-nil means show the images of display math on their own line.
Text before or after it on the same line is shown on the previous,
resp. next line.  The buffer text is not changed."
  :type 'boolean)

(defcustom lean-ts-math-live-preview t
  "Non-nil means preview the math being edited next to its source.
Inline math is previewed after its closing delimiter, display math on
the next line."
  :type 'boolean)

(defcustom lean-ts-math-live-delay 0.3
  "Seconds without edits before the math being edited is re-rendered."
  :type 'number)

(defvar lean-ts-math--backends nil
  "Alist of (NAME . PLIST), see `lean-ts-math-define-backend'.")

(defun lean-ts-math-define-backend (name &rest plist)
  "Register backend NAME with the functions in PLIST.

:place ENTRIES   Required.  Preview each entry (BEG END TEX DISPLAY) of
                 ENTRIES with an overlay over BEG..END, reusing an
                 existing preview with the same bounds.  TEX is the
                 source without delimiters, DISPLAY is non-nil for
                 display math.  The overlays must exist when :place
                 returns; the images may arrive later.
:overlay-p OV    Required.  Non-nil if OV is a preview overlay.
:reveal OV       Required.  Show the source under OV.  It must stay
                 shown if OV's image arrives later, also when OV is
                 placed again (live preview of the math being edited).
:conceal OV      Required.  Show OV's image.
:image OV        Optional.  Return OV's image spec, or nil if it has
                 none yet.  Needed to center and break display math.
:setup           Optional.  Called in the buffer when the mode is
:teardown        enabled, resp. disabled.

Previews are removed with `delete-overlay'.  A backend whose images
arrive asynchronously should call `lean-ts-math-image-updated' on
the overlay when they do."
  (dolist (k '(:place :overlay-p :reveal :conceal))
    (unless (functionp (plist-get plist k))
      (error "Backend %s: %s must be a function" name k)))
  (setf (alist-get name lean-ts-math--backends) plist))

(defvar lean-ts-math-mode)

(defvar-local lean-ts-math--backend nil
  "Plist of the backend used in this buffer.")

(defvar-local lean-ts-math--parser nil
  "The Lean parser whose notifications are tracked.")

(defvar-local lean-ts-math--dirty nil
  "(BEG . END) markers of the region to re-render, or nil.")

(defvar-local lean-ts-math--revealed nil
  "Preview overlays whose source is shown.")

(defvar-local lean-ts-math--layouts nil
  "Layout overlays, see `lean-ts-math--layout'.")

(defvar-local lean-ts-math--live-watch nil
  "Overlay over the math being edited; its changes trigger re-rendering.")

(defvar-local lean-ts-math--live-show nil
  "Empty overlay showing the live preview.")

(defvar-local lean-ts-math--live-timer nil
  "Debounce timer for re-rendering the math being edited.")

(defvar-local lean-ts-math--live-ov nil
  "Preview overlay of the math being edited, or nil.")

(defvar lean-ts-math--query nil
  "Compiled query for doc comments.")

(defun lean-ts-math--get-backend (name)
  "Return the plist of backend NAME, loading it if needed."
  (or (alist-get name lean-ts-math--backends)
      (and (require (intern (format "lean-ts-math-%s" name)) nil t)
           (alist-get name lean-ts-math--backends))
      (user-error "Unknown lean-ts-math backend: %s" name)))

(defun lean-ts-math--call (key &rest args)
  "Call the function KEY of the current backend with ARGS."
  (when-let* ((f (plist-get lean-ts-math--backend key)))
    (apply f args)))

;;;; Finding the math

(defun lean-ts-math--comments (&optional beg end)
  "Return the doc comment nodes between BEG and END."
  (unless lean-ts-math--query
    (setq lean-ts-math--query
          (treesit-query-compile 'lean '((doc_comment) @c (mod_doc_comment) @c))))
  (mapcar #'cdr (treesit-query-capture
                 (treesit-parser-root-node lean-ts-math--parser)
                 lean-ts-math--query beg end)))

(defun lean-ts-math--scan (beg end)
  "Return entries (BEG END TEX DISPLAY) for the math between BEG and END.
Math is a code span preceded by $ (inline) or $$ (display), as in
Verso.  Other code spans are skipped."
  (let (res)
    (save-excursion
      (goto-char beg)
      (while (re-search-forward "`+" end t)
        (let* ((open (match-beginning 0))
               (n (- (match-end 0) open))
               (content (point))
               (start (save-excursion
                        (goto-char open)
                        (skip-chars-backward "$" (max beg (- open 2)))
                        (point)))
               (math (and (< start open) (not (eq (char-before start) ?\\))))
               close)
          ;; The span closes at the next run of exactly N backticks.
          (while (and (not close) (re-search-forward "`+" end t))
            (when (= n (- (match-end 0) (match-beginning 0)))
              (setq close (match-beginning 0))))
          (cond ((not close) (goto-char content))
                (math
                 (let ((tex (buffer-substring-no-properties content close)))
                   (unless (string-blank-p tex)
                     (push (list start (point) tex (= (- open start) 2))
                           res))))))))
    (nreverse res)))

(defun lean-ts-math--fragments (&optional beg end)
  "Return entries (BEG END TEX DISPLAY) for the math in the doc comments
between BEG and END."
  (mapcan (lambda (c)
            (let* ((s (treesit-node-start c))
                   (e (treesit-node-end c))
                   (ie (if (and (>= (- e s) 5)
                                (equal (buffer-substring-no-properties (- e 2) e)
                                       "-/"))
                           (- e 2)
                         e)))
              (lean-ts-math--scan (min (+ s 3) ie) ie)))
          (lean-ts-math--comments beg end)))

;;;; Previews

(defun lean-ts-math--overlays (&optional beg end)
  "Return the preview overlays between BEG and END."
  (seq-filter (lambda (o) (lean-ts-math--call :overlay-p o))
              (overlays-in (or beg (point-min)) (or end (point-max)))))

(defun lean-ts-math--overlay (beg end)
  "Return the preview overlay spanning exactly BEG..END."
  (seq-find (lambda (o) (and (= beg (overlay-start o)) (= end (overlay-end o))))
            (lean-ts-math--overlays beg end)))

(defun lean-ts-math--center-space (img)
  "Return a space that centers IMG following it."
  (propertize " " 'face 'default
              'display `(space :align-to (- center (0.55 . ,img)))))

(defun lean-ts-math--layout-strings (ov)
  "Return (BEFORE . AFTER) strings laying out the preview OV, or nil.
Only display math with an image is laid out."
  (when-let* (((nth 1 (overlay-get ov 'lean-ts-math-source)))
              (img (lean-ts-math--call :image ov)))
    (let* ((alone-before (save-excursion (goto-char (overlay-start ov))
                                         (skip-chars-backward " \t")
                                         (bolp)))
           (alone-after (save-excursion (goto-char (overlay-end ov))
                                        (skip-chars-forward " \t")
                                        (eolp)))
           (break lean-ts-math-display-own-line)
           (before (concat
                    (and break (not alone-before) "\n")
                    (and lean-ts-math-center-display (or break alone-before)
                         (lean-ts-math--center-space img))))
           (after (and break (not alone-after) "\n")))
      (unless (and (string-empty-p before) (null after))
        (cons (and (not (string-empty-p before)) before) after)))))

(defun lean-ts-math--unlayout (ov)
  "Remove the layout of the preview OV."
  (when-let* ((l (overlay-get ov 'lean-ts-math-layout)))
    (delete-overlay l)
    (setq lean-ts-math--layouts (delq l lean-ts-math--layouts))
    (overlay-put ov 'lean-ts-math-layout nil)))

(defun lean-ts-math--layout (ov)
  "Center display math OV and put it on its own line, per the options.
This uses a separate overlay, so that the backend's overlay
properties are left alone."
  (lean-ts-math--unlayout ov)
  (when-let* ((s (lean-ts-math--layout-strings ov))
              (l (make-overlay (overlay-start ov) (overlay-end ov))))
    (overlay-put l 'evaporate t)
    (overlay-put l 'lean-ts-math-preview ov)
    (overlay-put l 'before-string (car s))
    (overlay-put l 'after-string (cdr s))
    (overlay-put ov 'lean-ts-math-layout l)
    (push l lean-ts-math--layouts)))

(defun lean-ts-math--gc-layouts ()
  "Delete the layouts of deleted previews."
  (dolist (l lean-ts-math--layouts)
    (unless (overlay-buffer (overlay-get l 'lean-ts-math-preview))
      (delete-overlay l)
      (setq lean-ts-math--layouts (delq l lean-ts-math--layouts)))))

(defun lean-ts-math-image-updated (ov)
  "Update the layout of the preview OV after its image changed.
Backends call this when an image arrives, see
`lean-ts-math-define-backend'."
  (when-let* ((buf (overlay-buffer ov)))
    (with-current-buffer buf
      (when lean-ts-math-mode
        (cond ((eq ov lean-ts-math--live-ov) (lean-ts-math--live-display))
              ((not (memq ov lean-ts-math--revealed))
               (lean-ts-math--layout ov)))))))

(defun lean-ts-math--place (entries)
  "Preview ENTRIES, skipping those whose preview is up to date."
  (when-let* ((todo (seq-remove
                     (lambda (e)
                       (when-let* ((ov (lean-ts-math--overlay (nth 0 e) (nth 1 e))))
                         (equal (overlay-get ov 'lean-ts-math-source) (cddr e))))
                     entries)))
    (lean-ts-math--call :place todo)
    (dolist (e todo)
      (when-let* ((ov (lean-ts-math--overlay (nth 0 e) (nth 1 e))))
        (overlay-put ov 'lean-ts-math-source (cddr e))
        (unless (memq ov lean-ts-math--revealed)
          (lean-ts-math--layout ov))))))

(defun lean-ts-math--mark-dirty (beg end)
  "Add BEG..END to the region to re-render."
  (let ((beg (max beg (point-min)))
        (end (min end (point-max))))
    (if-let* ((d lean-ts-math--dirty))
        (progn (when (< beg (car d)) (set-marker (car d) beg))
               (when (> end (cdr d)) (set-marker (cdr d) end)))
      (setq lean-ts-math--dirty (cons (copy-marker beg) (copy-marker end t))))))

(defun lean-ts-math--after-change (beg end _len)
  "Mark BEG..END for re-rendering."
  (lean-ts-math--mark-dirty beg end))

(defun lean-ts-math--notifier (ranges _parser)
  "Mark the RANGES whose syntax tree changed for re-rendering."
  (dolist (r ranges)
    (lean-ts-math--mark-dirty (car r) (cdr r))))

(defun lean-ts-math--refresh (pt)
  "Re-render the math in the dirty region, except the fragment at PT.
That fragment stays dirty."
  (let ((beg (car lean-ts-math--dirty))
        (end (cdr lean-ts-math--dirty)))
    ;; An edit can change the math anywhere in its doc comment.
    (dolist (c (lean-ts-math--comments beg end))
      (set-marker beg (min beg (treesit-node-start c)))
      (set-marker end (max end (treesit-node-end c))))
    (let* ((frags (lean-ts-math--fragments beg end))
           (here (seq-find (lambda (f) (and (<= (nth 0 f) pt) (< pt (nth 1 f))))
                           frags)))
      (dolist (ov (lean-ts-math--overlays beg end))
        (unless (seq-find (lambda (f) (and (= (nth 0 f) (overlay-start ov))
                                           (= (nth 1 f) (overlay-end ov))))
                          frags)
          (lean-ts-math--unlayout ov)
          (delete-overlay ov)))
      (lean-ts-math--place (remq here frags))
      (if here
          (progn (set-marker beg (nth 0 here))
                 (set-marker end (nth 1 here)))
        (set-marker beg nil)
        (set-marker end nil)
        (setq lean-ts-math--dirty nil)))))

(defun lean-ts-math--update-reveal (pt)
  "Reveal the previews at PT and conceal the others."
  (let ((new (seq-filter (lambda (o) (lean-ts-math--call :overlay-p o))
                         (overlays-at pt))))
    (dolist (o lean-ts-math--revealed)
      (when (and (overlay-buffer o) (not (memq o new)))
        (lean-ts-math--call :conceal o)
        (lean-ts-math--layout o)))
    (dolist (o new)
      (unless (memq o lean-ts-math--revealed)
        (lean-ts-math--unlayout o)
        (lean-ts-math--call :reveal o)))
    (setq lean-ts-math--revealed new)))

;;;; Live preview of the math being edited

(defun lean-ts-math--fragment-at (pt)
  "Return the entry of the math containing PT, or nil.
As for overlays, the math's end position is not contained."
  (seq-find (lambda (f) (and (<= (nth 0 f) pt) (< pt (nth 1 f))))
            (lean-ts-math--fragments (max (point-min) (1- pt))
                                     (min (point-max) (1+ pt)))))

(defun lean-ts-math--live-string (img display end)
  "Return the string showing IMG after math ending at END.
DISPLAY non-nil means display math, shown on its own line."
  (let ((s (propertize " " 'display img)))
    (if (not display)
        s
      (concat "\n"
              (and lean-ts-math-center-display (lean-ts-math--center-space img))
              s
              (and (save-excursion (goto-char end)
                                   (skip-chars-forward " \t")
                                   (not (eolp)))
                   "\n")))))

(defun lean-ts-math--live-display ()
  "Show the image of `lean-ts-math--live-ov' in the live preview.
Keep the previous image if there is none yet."
  (when-let* ((show lean-ts-math--live-show)
              ((overlay-buffer show))
              (ov lean-ts-math--live-ov)
              ((overlay-buffer ov))
              (img (lean-ts-math--call :image ov)))
    (overlay-put show 'after-string
                 (lean-ts-math--live-string
                  img (overlay-get show 'lean-ts-math-display)
                  (overlay-start show)))))

(defun lean-ts-math--live-render (buf)
  "Render the math at point in BUF, keeping its source shown."
  (when (buffer-live-p buf)
    (with-current-buffer buf
      (setq lean-ts-math--live-timer nil)
      (when lean-ts-math-mode
        (with-demoted-errors "lean-ts-math: %S"
          (treesit-parser-root-node lean-ts-math--parser)
          (when-let* ((f (lean-ts-math--fragment-at (point))))
            (lean-ts-math--place (list f))
            (when-let* ((ov (lean-ts-math--overlay (nth 0 f) (nth 1 f))))
              (unless (memq ov lean-ts-math--revealed)
                (lean-ts-math--unlayout ov)
                (lean-ts-math--call :reveal ov)
                (push ov lean-ts-math--revealed))
              (setq lean-ts-math--live-ov ov)
              (lean-ts-math--live-display))))))))

(defun lean-ts-math--live-schedule ()
  "Re-render the math at point after `lean-ts-math-live-delay'."
  (when (timerp lean-ts-math--live-timer)
    (cancel-timer lean-ts-math--live-timer))
  (setq lean-ts-math--live-timer
        (run-with-timer lean-ts-math-live-delay nil
                        #'lean-ts-math--live-render (current-buffer))))

(defun lean-ts-math--live-changed (_ov after &rest _)
  "Overlay modification hook: debounce re-rendering if AFTER."
  (when after
    (lean-ts-math--live-schedule)))

(defun lean-ts-math--live-stop ()
  "Remove the live preview."
  (when (timerp lean-ts-math--live-timer)
    (cancel-timer lean-ts-math--live-timer))
  (when lean-ts-math--live-watch (delete-overlay lean-ts-math--live-watch))
  (when lean-ts-math--live-show (delete-overlay lean-ts-math--live-show))
  (setq lean-ts-math--live-timer nil
        lean-ts-math--live-watch nil
        lean-ts-math--live-show nil
        lean-ts-math--live-ov nil))

(defun lean-ts-math--live-update (pt)
  "Track the math at PT for the live preview."
  (if-let* ((f (and lean-ts-math-live-preview (lean-ts-math--fragment-at pt))))
      (pcase-let* ((`(,beg ,end ,tex ,display) f)
                   (watch lean-ts-math--live-watch)
                   (show lean-ts-math--live-show)
                   (ov (or (lean-ts-math--overlay beg end)
                           (seq-find (lambda (o) (lean-ts-math--call :overlay-p o))
                                     (overlays-at pt)))))
        (if (and watch (overlay-buffer watch))
            (move-overlay watch beg end)
          (setq watch (make-overlay beg end nil t))
          (overlay-put watch 'modification-hooks '(lean-ts-math--live-changed))
          (setq lean-ts-math--live-watch watch))
        (if (and show (overlay-buffer show))
            (move-overlay show end end)
          (setq lean-ts-math--live-show (make-overlay end end)))
        (overlay-put lean-ts-math--live-show 'lean-ts-math-display display)
        (unless (eq ov lean-ts-math--live-ov)
          (overlay-put lean-ts-math--live-show 'after-string nil)
          (setq lean-ts-math--live-ov ov))
        (lean-ts-math--live-display)
        ;; New math, or math changed before it was tracked.
        (unless (or lean-ts-math--live-timer
                    (and ov (equal (overlay-get ov 'lean-ts-math-source)
                                   (list tex display))))
          (lean-ts-math--live-schedule)))
    (lean-ts-math--live-stop)))

(defun lean-ts-math--post-command ()
  "Re-render edited math and update the revealed previews."
  (with-demoted-errors "lean-ts-math: %S"
    ;; Reparse now, so that the notifier runs before the refresh.
    (treesit-parser-root-node lean-ts-math--parser)
    (lean-ts-math--gc-layouts)
    (when lean-ts-math--dirty
      (lean-ts-math--refresh (point)))
    (lean-ts-math--update-reveal (point))
    (lean-ts-math--live-update (point))))

;;;###autoload
(define-minor-mode lean-ts-math-mode
  "Show the math of Verso doc comments as images, and the source at point.
The images are made by `lean-ts-math-backend'."
  :lighter nil
  (if lean-ts-math-mode
      (let ((parser (car (treesit-parser-list nil 'lean))))
        (unless parser
          (setq lean-ts-math-mode nil)
          (user-error "No Lean parser in this buffer"))
        (setq lean-ts-math--backend (lean-ts-math--get-backend lean-ts-math-backend)
              lean-ts-math--parser parser)
        (lean-ts-math--call :setup)
        (treesit-parser-add-notifier parser #'lean-ts-math--notifier)
        (add-hook 'after-change-functions #'lean-ts-math--after-change nil t)
        (add-hook 'post-command-hook #'lean-ts-math--post-command nil t)
        (lean-ts-math--place (lean-ts-math--fragments))
        (lean-ts-math--update-reveal (point))
        (lean-ts-math--live-update (point)))
    (lean-ts-math--live-stop)
    (remove-hook 'after-change-functions #'lean-ts-math--after-change t)
    (remove-hook 'post-command-hook #'lean-ts-math--post-command t)
    (when (treesit-parser-p lean-ts-math--parser)
      (treesit-parser-remove-notifier lean-ts-math--parser #'lean-ts-math--notifier))
    (mapc #'delete-overlay lean-ts-math--layouts)
    (when lean-ts-math--backend
      (mapc #'delete-overlay (lean-ts-math--overlays))
      (lean-ts-math--call :teardown))
    (setq lean-ts-math--backend nil
          lean-ts-math--parser nil
          lean-ts-math--dirty nil
          lean-ts-math--layouts nil
          lean-ts-math--revealed nil)))

(provide 'lean-ts-math)
;;; lean-ts-math.el ends here
