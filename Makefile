COMPOSE := docker compose
RUN := $(COMPOSE) run --rm
GENERATOR_DIR ?= ../llm_based_ts_generation
PSQL := psql -U "$$POSTGRES_USER" -d "$$POSTGRES_DB"
URL = http://$$($(COMPOSE) port api 8000)

.PHONY: help env start open status logs up down import build index all test psql generator-dump clean

help:
	@echo "make start   start everything; imports and builds the data on the first run"
	@echo "make open    open the map in a browser"
	@echo "make status  containers, row counts and API health"
	@echo "make logs    follow the logs of the running services"
	@echo "make all     redo the import, build and index"
	@echo "make import | build | index   a single stage"
	@echo "make generator-dump   refresh data/osm_export.jsonl in GENERATOR_DIR"
	@echo "make psql | test | down"
	@echo "make clean   stop and DELETE the database and index volumes"

env:
	@test -f .env || { sed -e "s/^POSTGRES_PASSWORD=.*/POSTGRES_PASSWORD=$$(openssl rand -hex 16)/" \
		-e "s/^ELASTIC_PASSWORD=.*/ELASTIC_PASSWORD=$$(openssl rand -hex 16)/" .env.example > .env \
		&& echo "created .env with random passwords"; }

start: up
	@$(COMPOSE) exec -T db sh -c '$(PSQL) -tAc "SELECT to_regclass('"'osm.admin'"')"' | grep -q admin || $(MAKE) import
	@curl -fs -o /dev/null "$(URL)/health" || $(RUN) pipeline geobase all
	@echo "map $(URL)/map"
	@echo "api $(URL)/docs"

open:
	@open "$(URL)/map" 2>/dev/null || xdg-open "$(URL)/map"

status:
	@$(COMPOSE) ps
	@$(COMPOSE) exec -T db sh -c '$(PSQL) -c "SELECT type, count(*) FROM geo.export GROUP BY 1 ORDER BY 2"'
	@curl -s "$(URL)/health"; echo

logs:
	$(COMPOSE) logs -f --tail 50

up: env
	$(COMPOSE) up -d --build --wait db elasticsearch api

down:
	$(COMPOSE) --profile jobs down

import:
	$(RUN) --build importer

build:
	$(RUN) --build pipeline geobase build

index:
	$(RUN) --build pipeline geobase index

all: up import
	$(RUN) pipeline geobase all

test:
	docker build -q --target test -t geobase/app:test . && docker run --rm geobase/app:test

psql:
	$(COMPOSE) exec db sh -c '$(PSQL)'

generator-dump:
	@set -a; . ./.env; set +a; \
	export GEOBASE_DSN="postgresql://$$POSTGRES_USER:$$POSTGRES_PASSWORD@host.docker.internal:$${PG_HOST_PORT:-5432}/$$POSTGRES_DB"; \
	unset COMPOSE_PROJECT_NAME; cd "$(GENERATOR_DIR)" && docker compose run --rm -e GEOBASE_DSN \
		-v "$$PWD/data:/dump" generator --geobase osm_db export -o /dump/osm_export.jsonl

clean:
	$(COMPOSE) --profile jobs down -v
