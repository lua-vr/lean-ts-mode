;;; lean-ts-marginalia.el --- Marginal annotations for lean-ts-mode  -*- lexical-binding: t; -*-

;; Copyright (C) 2026  Lua Viana Reis

;; Author: Lua Viana Reis <me@lua.blog.br>
;; Keywords:

;; This program is free software; you can redistribute it and/or modify
;; it under the terms of the GNU General Public License as published by
;; the Free Software Foundation, either version 3 of the License, or
;; (at your option) any later version.

;; This program is distributed in the hope that it will be useful,
;; but WITHOUT ANY WARRANTY; without even the implied warranty of
;; MERCHANTABILITY or FITNESS FOR A PARTICULAR PURPOSE.  See the
;; GNU General Public License for more details.

;; You should have received a copy of the GNU General Public License
;; along with this program.  If not, see <https://www.gnu.org/licenses/>.

;;; Commentary:

;; Elaboration progress indicator, after the task gutter of the VSCode
;; extension (vscode-lean4/src/taskgutter.ts): the lines the server
;; reports as still being processed through `$/lean/fileProgress' get
;; a bar, colored like diff-hl's changed lines, or like its deleted
;; ones where processing stopped with a fatal error.  The bar goes in
;; a fringe or a margin, see `lean-ts-marginalia-progress-indicator'.
;;
;; Goal marks, also after the VSCode extension: the left margin gets a
;; check mark on the first line of each finished theorem, and a cross
;; on the last line of each tactic block with unsolved goals.

;;; Code:

(require 'eglot)
(require 'lean-ts-server)

(defgroup lean-ts-marginalia nil
  "Marginal annotations for Lean buffers."
  :prefix "lean-ts-marginalia-"
  :group 'lean-ts)

;;;; Elaboration progress

(defcustom lean-ts-marginalia-progress-indicator 'left-fringe
  "Where `lean-ts-marginalia-mode' shows the bar marking the lines Lean
is still processing.  Fringes are not available on text terminals, use
a margin there.  The margin is widened as needed when the mode is
enabled, so re-enable it in open buffers after changing this."
  :type '(choice (const :tag "Left fringe" left-fringe)
                 (const :tag "Right fringe" right-fringe)
                 (const :tag "Left margin" left-margin)
                 (const :tag "Right margin" right-margin)))

(defcustom lean-ts-marginalia-progress-margin-string "▎"
  "String drawn in the margin for each line Lean is still processing.
Only used when `lean-ts-marginalia-progress-indicator' is a margin."
  :type 'string)

(defcustom lean-ts-marginalia-progress-delay 0.1
  "Seconds to wait before redrawing the progress indicator.
Progress notifications arriving within this time of each other are
drawn together."
  :type 'number)

(defface lean-ts-marginalia-processing
  '((t :foreground "gold"))
  "Face of the progress indicator on lines Lean is still processing.")

(defface lean-ts-marginalia-fatal-error
  '((t :foreground "firebrick"))
  "Face of the progress indicator on lines where Lean stopped processing.")

(when (fboundp 'define-fringe-bitmap)
  ;; A single row repeated over the whole line height, so that the
  ;; bars of consecutive lines join up.
  (define-fringe-bitmap 'lean-ts-marginalia-progress
    [#b00111100] nil nil '(center t)))

(defvar lean-ts-marginalia-mode)

(defvar-local lean-ts-marginalia--processing nil
  "The `processing' ranges of the last `$/lean/fileProgress' notification.")

(defvar-local lean-ts-marginalia--progress-timer nil
  "Timer for the pending redraw of the progress indicator, if any.")

(cl-defmethod eglot-handle-notification
  ((_server lean-ts-eglot-server) (_method (eql $/lean/fileProgress))
   &key textDocument processing &allow-other-keys)
  "Record the PROCESSING ranges of TEXTDOCUMENT and schedule a redraw."
  (when-let* ((path (eglot-uri-to-path (plist-get textDocument :uri)))
              (buf (find-buffer-visiting path)))
    (with-current-buffer buf
      ;; Recorded even with the mode off, for it to draw when enabled.
      (setq lean-ts-marginalia--processing processing)
      ;; Like VSCode, throttle rather than debounce: redraw a fixed
      ;; delay after the first notification, with the latest state.
      (when (and lean-ts-marginalia-mode
                 (not lean-ts-marginalia--progress-timer))
        (setq lean-ts-marginalia--progress-timer
              (run-with-timer lean-ts-marginalia-progress-delay nil
                              #'lean-ts-marginalia--progress-timeout buf))))))

(defun lean-ts-marginalia--progress-timeout (buf)
  "Redraw the progress indicator of BUF."
  (when (buffer-live-p buf)
    (with-current-buffer buf
      (setq lean-ts-marginalia--progress-timer nil)
      (lean-ts-marginalia--progress-update))))

(defun lean-ts-marginalia--progress-prefix (fatal)
  "Line prefix drawing the progress indicator, red if FATAL."
  (let ((face (if fatal
                  'lean-ts-marginalia-fatal-error
                'lean-ts-marginalia-processing))
        (where lean-ts-marginalia-progress-indicator))
    (propertize
     " " 'display
     (if (memq where '(left-fringe right-fringe))
         (list where 'lean-ts-marginalia-progress face)
       `((margin ,where)
         ,(propertize lean-ts-marginalia-progress-margin-string
                      'face face
                      'help-echo (if fatal
                                     "Processing stopped"
                                   "Processing ...")))))))

(defun lean-ts-marginalia--line-position (line)
  "Position of the start of the zero-based LINE, or `point-max'."
  (goto-char (point-min))
  (forward-line line)
  (point))

(defun lean-ts-marginalia--progress-update ()
  "Redraw the progress indicator from `lean-ts-marginalia--processing'."
  (save-excursion
    (save-restriction
      (widen)
      (remove-overlays nil nil 'lean-ts-marginalia-progress t)
      (when lean-ts-marginalia-mode
        (seq-doseq (info lean-ts-marginalia--processing)
          (let* ((range (plist-get info :range))
                 (beg (lean-ts-marginalia--line-position
                       (plist-get (plist-get range :start) :line)))
                 ;; The range's end line is included, like the
                 ;; whole-line ranges VSCode decorates.
                 (end (lean-ts-marginalia--line-position
                       (1+ (plist-get (plist-get range :end) :line))))
                 (ov (make-overlay beg end)))
            (overlay-put ov 'lean-ts-marginalia-progress t)
            (overlay-put ov 'evaporate t)
            ;; Only `line-prefix': a `wrap-prefix' would override the
            ;; one of `visual-wrap-prefix-mode' and shift the text of
            ;; continuation lines, so these don't get the bar.
            (overlay-put ov 'line-prefix
                         (lean-ts-marginalia--progress-prefix
                          ;; LeanFileProgressKind.FatalError
                          (eql (plist-get info :kind) 2)))))))))

;;;; Goal marks

(defcustom lean-ts-marginalia-checked "✓"
  "String drawn in the left margin on the first line of a finished theorem."
  :type 'string)

(defcustom lean-ts-marginalia-unsolved "✗"
  "String drawn in the left margin on the last line of a tactic block
with unsolved goals."
  :type 'string)

(defface lean-ts-marginalia-checked
  '((t :inherit success))
  "Face of `lean-ts-marginalia-checked'.")

(defface lean-ts-marginalia-unsolved
  '((t :inherit error))
  "Face of `lean-ts-marginalia-unsolved'.")

(defvar-local lean-ts-marginalia--goals nil
  "Diagnostics with `leanTags' in the last `textDocument/publishDiagnostics'.")

(cl-defmethod eglot-handle-notification :before
  ((server lean-ts-eglot-server)
   (_method (eql textDocument/publishDiagnostics))
   &key uri diagnostics version &allow-other-keys)
  "Record the goal DIAGNOSTICS of URI and redraw the goal marks."
  (when-let* ((path (expand-file-name (eglot-uri-to-path uri)))
              (buf (eglot--find-buffer-visiting server path)))
    (with-current-buffer buf
      ;; Like Eglot, ignore diagnostics of an older version of the text.
      (unless (and version (/= version eglot--docver))
        ;; Recorded even with the mode off, for it to draw when enabled.
        (setq lean-ts-marginalia--goals
              (seq-filter (lambda (d) (plist-get d :leanTags)) diagnostics))
        (lean-ts-marginalia--goals-update)))))

(defun lean-ts-marginalia--last-line (range)
  "Zero-based last line of RANGE, not counting an end at a line start."
  (let ((start (plist-get (plist-get range :start) :line))
        (end (plist-get range :end)))
    (if (and (eql (plist-get end :character) 0)
             (> (plist-get end :line) start))
        (1- (plist-get end :line))
      (plist-get end :line))))

(defun lean-ts-marginalia--goal-lines ()
  "Alist of zero-based lines and the mark they get, `checked' or `unsolved'."
  (let (marks)
    (seq-doseq (diag lean-ts-marginalia--goals)
      (let ((tags (plist-get diag :leanTags)))
        (cond
         ;; LeanDiagnosticTag.unsolvedGoals.  The error starts at `by',
         ;; its full range ends where the proof is to be continued.
         ((seq-contains-p tags 1)
          (setf (alist-get (lean-ts-marginalia--last-line
                            (or (plist-get diag :fullRange)
                                (plist-get diag :range)))
                           marks)
                'unsolved))
         ;; LeanDiagnosticTag.goalsAccomplished, on the whole theorem.
         ((seq-contains-p tags 2)
          (let ((line (plist-get (plist-get (plist-get diag :range) :start)
                                 :line)))
            (unless (alist-get line marks)
              (push (cons line 'checked) marks)))))))
    marks))

(defun lean-ts-marginalia--goals-update ()
  "Redraw the goal marks from `lean-ts-marginalia--goals'."
  (save-excursion
    (save-restriction
      (widen)
      (remove-overlays nil nil 'lean-ts-marginalia-goal t)
      (when lean-ts-marginalia-mode
        (pcase-dolist (`(,line . ,mark) (lean-ts-marginalia--goal-lines))
          (let* ((pos (lean-ts-marginalia--line-position line))
                 ;; Empty, so that text typed at the line start goes
                 ;; after the mark.
                 (ov (make-overlay pos pos))
                 (checked (eq mark 'checked)))
            (overlay-put ov 'lean-ts-marginalia-goal t)
            (overlay-put ov 'before-string
                         (propertize
                          " " 'display
                          `((margin left-margin)
                            ,(propertize
                              (if checked
                                  lean-ts-marginalia-checked
                                lean-ts-marginalia-unsolved)
                              'face (if checked
                                        'lean-ts-marginalia-checked
                                      'lean-ts-marginalia-unsolved)
                              'help-echo (if checked
                                             "Goals accomplished"
                                           "Unsolved goals")))))))))))

;;;; Mode

(defun lean-ts-marginalia--reset ()
  "Remove the annotations once Eglot stops managing the buffer."
  (unless (eglot-managed-p)
    (setq lean-ts-marginalia--processing nil
          lean-ts-marginalia--goals nil)
    (lean-ts-marginalia--progress-update)
    (lean-ts-marginalia--goals-update)))

(defvar-local lean-ts-marginalia--saved-margin nil
  "List of (VAR OLD NEW), for each margin VAR the mode widened from OLD to NEW.")

(defun lean-ts-marginalia--apply-margins ()
  "Make the windows showing the buffer use its margin widths."
  (dolist (win (get-buffer-window-list nil nil t))
    (set-window-margins win left-margin-width right-margin-width)))

(defun lean-ts-marginalia--reserve-margin ()
  "Widen the margins to fit the goal marks and the progress indicator.
The margins are kept for as long as the mode is on, so that the text
doesn't shift whenever the marks or the indicator come and go."
  (let* ((goals (max (string-width lean-ts-marginalia-checked)
                     (string-width lean-ts-marginalia-unsolved)))
         (progress (string-width lean-ts-marginalia-progress-margin-string))
         (widths (pcase lean-ts-marginalia-progress-indicator
                   ('left-margin `((left-margin-width . ,(+ goals progress))))
                   ('right-margin `((left-margin-width . ,goals)
                                    (right-margin-width . ,progress)))
                   (_ `((left-margin-width . ,goals))))))
    (pcase-dolist (`(,var . ,new) widths)
      (let ((old (symbol-value var)))
        (when (< (or old 0) new)
          (push (list var old new) lean-ts-marginalia--saved-margin)
          (set var new))))
    (when lean-ts-marginalia--saved-margin
      (lean-ts-marginalia--apply-margins))))

(defun lean-ts-marginalia--release-margin ()
  "Undo `lean-ts-marginalia--reserve-margin'.
Leave a margin alone if something else resized it in the meantime."
  (when lean-ts-marginalia--saved-margin
    (pcase-dolist (`(,var ,old ,new) lean-ts-marginalia--saved-margin)
      (when (eql (symbol-value var) new)
        (set var old)))
    (setq lean-ts-marginalia--saved-margin nil)
    (lean-ts-marginalia--apply-margins)))

;;;###autoload
(define-minor-mode lean-ts-marginalia-mode
  "Show Lean's elaboration progress and goal marks beside the text.
The lines the server is still processing get a bar in the fringe or
margin chosen by `lean-ts-marginalia-progress-indicator'.  Finished
theorems get `lean-ts-marginalia-checked' in the left margin, and
tactic blocks with unsolved goals `lean-ts-marginalia-unsolved'."
  :group 'lean-ts-marginalia
  (lean-ts-marginalia--release-margin)
  (cond
   (lean-ts-marginalia-mode
    (lean-ts-marginalia--reserve-margin)
    (add-hook 'eglot-managed-mode-hook #'lean-ts-marginalia--reset nil t))
   (t
    (remove-hook 'eglot-managed-mode-hook #'lean-ts-marginalia--reset t)
    (when (timerp lean-ts-marginalia--progress-timer)
      (cancel-timer lean-ts-marginalia--progress-timer))
    (setq lean-ts-marginalia--progress-timer nil)))
  ;; Draw what was recorded so far, or erase it.
  (lean-ts-marginalia--progress-update)
  (lean-ts-marginalia--goals-update))

(provide 'lean-ts-marginalia)
;;; lean-ts-marginalia.el ends here
