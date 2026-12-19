.PHONY: setup-hooks test

setup-hooks:
	./scripts/setup/setup-hooks.sh

test:
	python3 -m pytest tests --junitxml=test-results/junit.xml
