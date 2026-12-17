SCRIPTS := bin/hs lib/common.sh $(wildcard libexec/hs-*)

.PHONY: check
check:
	@for f in $(SCRIPTS); do bash -n $$f || exit 1; done
	shellcheck -x -P SCRIPTDIR -S warning $(SCRIPTS)
	@! grep -rnE '([0-9]{1,3}\.){3}[0-9]{1,3}' bin lib libexec | grep -vE '127\.0\.0\.1|203\.0\.113\.' || (echo "hardcoded IP above"; exit 1)
	@echo ok
