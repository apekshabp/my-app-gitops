# Local validation helpers (helm >= 3.14, kubeconform)
CHART := charts/sample-app
ENV   ?= dev

.PHONY: lint template validate all
lint:
	helm lint $(CHART) -f $(CHART)/values.yaml -f environments/$(ENV)/values.yaml --strict

template:
	helm template sample-app $(CHART) -n sample-app -f environments/$(ENV)/values.yaml

validate:
	helm template sample-app $(CHART) -f environments/$(ENV)/values.yaml | \
	  kubeconform -strict -summary -kubernetes-version 1.36.0 -

all:
	@for e in $$(ls environments); do echo "== $$e"; $(MAKE) -s lint validate ENV=$$e || exit 1; done
