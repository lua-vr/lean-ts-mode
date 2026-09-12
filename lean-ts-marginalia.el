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
;; ones where processing stopped with a fatal error.  `lean-ts-marginalia-mode' toggles it, and the bar goes in a
;; fringe or a margin, see `lean-ts-marginalia-progress-indicator'.

;;; Code:

(require 'eglot)
(require 'lean-ts-server)

(defgroup lean-ts-marginalia nil
  "Marginal annotations for Lean buffers."
  :prefix "lean-ts-marginalia-"
  :group 'lean-ts)

(defvar lean-ts-marginalia-checked "✓")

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

(defun lean-ts-marginalia--progress-reset ()
  "Remove the progress indicator once Eglot stops managing the buffer."
  (unless (eglot-managed-p)
    (setq lean-ts-marginalia--processing nil)
    (lean-ts-marginalia--progress-update)))

(defvar-local lean-ts-marginalia--saved-margin nil
  "List (VAR OLD NEW) if the mode widened margin VAR from OLD to NEW.")

(defun lean-ts-marginalia--apply-margins ()
  "Make the windows showing the buffer use its margin widths."
  (dolist (win (get-buffer-window-list nil nil t))
    (set-window-margins win left-margin-width right-margin-width)))

(defun lean-ts-marginalia--reserve-margin ()
  "Widen the margin holding the progress indicator to fit it, if needed.
The margin is kept for as long as the mode is on, so that the text
doesn't shift whenever processing starts or ends."
  (when-let* ((var (pcase lean-ts-marginalia-progress-indicator
                     ('left-margin 'left-margin-width)
                     ('right-margin 'right-margin-width))))
    (let ((old (symbol-value var))
          (new (string-width lean-ts-marginalia-progress-margin-string)))
      (when (< (or old 0) new)
        (setq lean-ts-marginalia--saved-margin (list var old new))
        (set var new)
        (lean-ts-marginalia--apply-margins)))))

(defun lean-ts-marginalia--release-margin ()
  "Undo `lean-ts-marginalia--reserve-margin'.
Leave the margin alone if something else resized it in the meantime."
  (pcase-let ((`(,var ,old ,new) lean-ts-marginalia--saved-margin))
    (setq lean-ts-marginalia--saved-margin nil)
    (when (and var (eql (symbol-value var) new))
      (set var old)
      (lean-ts-marginalia--apply-margins))))

;;;###autoload
(define-minor-mode lean-ts-marginalia-mode
  "Show Lean's elaboration progress beside the text.
The lines the server is still processing get a bar in the fringe or
margin chosen by `lean-ts-marginalia-progress-indicator'."
  :group 'lean-ts-marginalia
  (lean-ts-marginalia--release-margin)
  (cond
   (lean-ts-marginalia-mode
    (lean-ts-marginalia--reserve-margin)
    (add-hook 'eglot-managed-mode-hook #'lean-ts-marginalia--progress-reset nil t))
   (t
    (remove-hook 'eglot-managed-mode-hook #'lean-ts-marginalia--progress-reset t)
    (when (timerp lean-ts-marginalia--progress-timer)
      (cancel-timer lean-ts-marginalia--progress-timer))
    (setq lean-ts-marginalia--progress-timer nil)))
  ;; Draw the progress recorded so far, or erase it.
  (lean-ts-marginalia--progress-update))

(provide 'lean-ts-marginalia)
;;; lean-ts-marginalia.el ends here
