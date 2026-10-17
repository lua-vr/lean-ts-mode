;;; lean-ts-lake.el --- Lake commands for `lean-ts-mode'  -*- lexical-binding: t; -*-

;; Copyright (c) 2025 Lua Viana Reis. All rights reserved.

;; Author: Lua <me@lua.blog.br>
;; Keywords: languages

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

;; 

;;; Code:

(require 'project)

(defvar lean-ts-lake-command "lake"
  "The command to run Lake.")

(defvar lean-ts-lake-history nil
  "Minibuffer history for `lean-ts-lake'.")

(with-eval-after-load 'savehist
  (add-to-list 'savehist-additional-variables 'lean-ts-lake-history))

(defun lean-ts-lake (args)
  "Run Lake with ARGS in the project root."
  (interactive
   (list (read-string "Run command: lake " nil 'lean-ts-lake-history)))
  (let* ((default-directory (project-root (project-current t)))
         (command (concat lean-ts-lake-command " " args)))
    (if default-directory
        (compilation-start command t (lambda (_mode) (format "*lake %s*" args))))))

(defun lean-ts-lake-build ()
  "Run `lake build` in the project root."
  (interactive)
  (lean-ts-lake "build"))

(defun lean-ts-lake-cache-get ()
  "Run `lake exe cache get` in the project root."
  (interactive)
  (lean-ts-lake "exe cache get"))

(defun lean-ts-lake--current-file ()
  "Return the file of the current buffer, relative to the project root."
  (unless buffer-file-name
    (user-error "Buffer is not visiting a file"))
  (shell-quote-argument
   (file-relative-name buffer-file-name (project-root (project-current t)))))

(defun lean-ts-lake-build-file ()
  "Run `lake build` for the file visited by the current buffer."
  (interactive)
  (lean-ts-lake (concat "build " (lean-ts-lake--current-file))))

(defun lean-ts-lake-cache-get-file ()
  "Run `lake exe cache get` for the file visited by the current buffer."
  (interactive)
  (lean-ts-lake (concat "exe cache get " (lean-ts-lake--current-file))))

(provide 'lean-ts-lake)
;;; lean-ts-lake.el ends here
