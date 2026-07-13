KIMI ?= kimi
KIMI_MODEL ?= kimi-code/kimi-for-coding
HUGO ?= hugo
FILE ?=
FORCE ?=

.DEFAULT_GOAL := help

.PHONY: help translate check-i18n build

help:
	@printf '%s\n' \
	  'make translate FILE=content/posts/<slug>.md [FORCE=1]' \
	  'make check-i18n [FILE=content/posts/<slug>.en.md]' \
	  'make build'

translate:
	@test -n "$(FILE)" || { echo 'FILE is required; see make help.' >&2; exit 2; }
	@KIMI_BIN="$(KIMI)" KIMI_MODEL="$(KIMI_MODEL)" FORCE="$(FORCE)" \
		./scripts/translate-post.sh "$(FILE)"

check-i18n:
	@./scripts/check-i18n.sh $(FILE)

build: check-i18n
	@$(HUGO) --gc --minify
	@chmod -R a+rX public
